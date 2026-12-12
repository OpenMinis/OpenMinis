//
//  NativeOffloadUtils.m
//  MinisApp
//
//  Shared utilities for native offload CLI tools.
//

#import "NativeOffloadUtils.h"
#import "MinisAppDirectories.h"
#include "kernel/native_offload.h"
#import <CoreLocation/CoreLocation.h>
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
#else
#import <AppKit/AppKit.h>
#endif
#include "kernel/fs.h"
#include "kernel/task.h"
#include "fs/fd.h"
#include "fs/path.h"
#include <unistd.h>
#include <sys/select.h>

// ── Error code constants ──
NSString *const NOFF_ERR_AUTHORIZATION_DENIED       = @"authorization_denied";
NSString *const NOFF_ERR_AUTHORIZATION_NOT_DETERMINED = @"authorization_not_determined";
NSString *const NOFF_ERR_NOT_AVAILABLE              = @"not_available";
NSString *const NOFF_ERR_INVALID_ARGS               = @"invalid_args";
NSString *const NOFF_ERR_NO_DATA                    = @"no_data";
NSString *const NOFF_ERR_INTERNAL_ERROR             = @"internal_error";

// ── Argument helpers ──

NSString *_Nullable noff_find_arg(int argc, char **argv, const char *name) {
    for (int i = 1; i < argc - 1; i++) {
        if (strcmp(argv[i], name) == 0) {
            return [NSString stringWithUTF8String:argv[i + 1]];
        }
    }
    return nil;
}

BOOL noff_has_flag(int argc, char **argv, const char *name) {
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], name) == 0) return YES;
    }
    return NO;
}

NSString *_Nullable noff_get_subcommand(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        if (argv[i][0] != '-') {
            return [NSString stringWithUTF8String:argv[i]];
        }
        // Skip argument value for known option patterns (--key value)
        if (argv[i][0] == '-' && argv[i][1] == '-' && i + 1 < argc && argv[i + 1][0] != '-') {
            i++; // skip value
        }
    }
    return nil;
}

NSArray<NSString *> *noff_positional_args(int argc, char **argv) {
    NSMutableArray *args = [NSMutableArray array];
    BOOL foundSubcommand = NO;
    for (int i = 1; i < argc; i++) {
        if (argv[i][0] == '-') {
            // Skip option and its value
            if (argv[i][1] == '-' && i + 1 < argc && argv[i + 1][0] != '-') {
                i++;
            }
            continue;
        }
        if (!foundSubcommand) {
            foundSubcommand = YES;
            continue; // skip the subcommand itself
        }
        [args addObject:[NSString stringWithUTF8String:argv[i]]];
    }
    return args;
}

// BEGIN NoffKnownOptions
// [FEAT-261030-05] Unknown options. noff_find_arg / noff_has_flag only look for
// what a tool asks about, so an option a tool does not read (a typo, a name
// from another tool, `--key=value`) was silently ignored and the command ran
// without it. Each tool now lists what it reads and checks argv once.
NSArray<NSString *> *noff_common_options(void) {
    // --json: the CLI spec (§2.3) documents it on every tool; output is JSON
    // already, so it is accepted and does nothing (minis-browser-use reads its
    // own `--json <payload>`, which wins: a listed value option is checked first).
    return @[@"--help", @"-h", @"--compact", @"--quiet", @"-q", @"--json"];
}

static BOOL noff_token_is_option(NSString *t) {
    if (t.length < 2 || ![t hasPrefix:@"-"]) return NO;                 // "x", "-"
    if ([t rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound) return NO;
    NSScanner *sc = [NSScanner scannerWithString:t];
    double d = 0;
    if ([sc scanDouble:&d] && sc.isAtEnd) return NO;                    // "-10", "-33.8"
    return YES;
}

NSString *_Nullable noff_check_known_options(int argc, char *const *argv,
                                             NSArray<NSString *> *known,
                                             NSString **outHint) {
    NSMutableSet<NSString *> *flags = [NSMutableSet setWithArray:noff_common_options()];
    NSMutableSet<NSString *> *values = [NSMutableSet set];
    for (NSString *k in known) {
        if ([k hasSuffix:@"="]) [values addObject:[k substringToIndex:k.length - 1]];
        else [flags addObject:k];
    }
    for (int i = 1; i < argc; i++) {
        NSString *t = argv[i] ? ([NSString stringWithUTF8String:argv[i]] ?: @"") : @"";
        if ([t isEqualToString:@"--"]) break;
        if ([values containsObject:t]) { i++; continue; }               // its value, whatever it is
        if (!noff_token_is_option(t)) continue;
        if ([flags containsObject:t]) continue;
        NSRange eq = [t rangeOfString:@"="];
        if (outHint) {
            NSString *head = eq.location == NSNotFound ? nil : [t substringToIndex:eq.location];
            *outHint = (head && [values containsObject:head])
                ? [NSString stringWithFormat:@"write it as '%@ %@'", head, [t substringFromIndex:eq.location + 1]]
                : nil;
        }
        return t;
    }
    return nil;
}

NSString *noff_unknown_option_message(NSString *cmd, NSString *bad, NSString *_Nullable hint,
                                      NSArray<NSString *> *known) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *k in known) {
        NSString *n = [k hasSuffix:@"="] ? [k substringToIndex:k.length - 1] : k;
        if (![noff_common_options() containsObject:n] && ![names containsObject:n]) [names addObject:n];
    }
    NSString *head = hint ? [NSString stringWithFormat:@"unknown option: %@ (%@).", bad, hint]
                          : [NSString stringWithFormat:@"unknown option: %@.", bad];
    if (names.count == 0) return [NSString stringWithFormat:@"%@ %@ takes no options besides --compact / --quiet / --help.", head, cmd];
    return [NSString stringWithFormat:@"%@ %@ accepts %@", head, cmd, [names componentsJoinedByString:@", "]];
}
// END NoffKnownOptions

int noff_reject_unknown_options(int argc, char **argv, NSString *tool, NSString *action,
                                NSArray<NSString *> *known, int stdout_fd, BOOL compact, BOOL quiet) {
    NSString *hint = nil;
    NSString *bad = noff_check_known_options(argc, argv, known, &hint);
    if (!bad) return -1;
    NSDictionary *err = noff_json_error(tool, action, NOFF_ERR_INVALID_ARGS,
                                        noff_unknown_option_message(tool, bad, hint, known));
    noff_emit_json(stdout_fd, err, compact, quiet);
    return NOFF_EXIT_INVALID_ARGS;
}

// ── Date parsing ──

NSDate *_Nullable noff_parse_date(NSString *str) {
    if (!str || str.length == 0) return nil;

    // Relative: -7d, -2h, -30m
    if ([str hasPrefix:@"-"] && str.length >= 2) {
        unichar unit = [str characterAtIndex:str.length - 1];
        NSString *numStr = [str substringWithRange:NSMakeRange(1, str.length - 2)];
        NSInteger num = [numStr integerValue];
        if (num > 0) {
            NSTimeInterval interval = 0;
            switch (unit) {
                case 'd': interval = num * 86400; break;
                case 'h': interval = num * 3600; break;
                case 'm': interval = num * 60; break;
                default: break;
            }
            if (interval > 0) {
                return [NSDate dateWithTimeIntervalSinceNow:-interval];
            }
        }
    }

    // ISO 8601 variants
    NSISO8601DateFormatter *iso = [[NSISO8601DateFormatter alloc] init];
    iso.formatOptions = NSISO8601DateFormatWithInternetDateTime
                      | NSISO8601DateFormatWithFractionalSeconds;
    NSDate *d = [iso dateFromString:str];
    if (d) return d;

    // Without fractional seconds
    iso.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    d = [iso dateFromString:str];
    if (d) return d;

    // Date-only or datetime without timezone
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
    fmt.timeZone = [NSTimeZone localTimeZone];
    for (NSString *pattern in @[@"yyyy-MM-dd'T'HH:mm:ss",
                                 @"yyyy-MM-dd'T'HH:mm",
                                 @"yyyy-MM-dd"]) {
        fmt.dateFormat = pattern;
        d = [fmt dateFromString:str];
        if (d) return d;
    }

    return nil;
}

NSString *noff_format_date(NSDate *date) {
    if (!date) return @"";
    NSISO8601DateFormatter *fmt = [[NSISO8601DateFormatter alloc] init];
    fmt.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    fmt.timeZone = [NSTimeZone localTimeZone];
    return [fmt stringFromDate:date];
}

// ── All-day event helpers ──  [T-calendar-all-day]

BOOL noff_is_date_only_string(NSString *_Nullable str) {
    if (str.length != 10) return NO;
    // Positional check rather than a formatter: a formatter is lenient about
    // trailing text and would also accept "2026-12-01" as the prefix of a
    // datetime, which is exactly the case this must reject.
    for (NSUInteger i = 0; i < 10; i++) {
        unichar c = [str characterAtIndex:i];
        if (i == 4 || i == 7) {
            if (c != '-') return NO;
        } else if (c < '0' || c > '9') {
            return NO;
        }
    }
    return noff_parse_date(str) != nil;
}

void noff_all_day_bounds(NSDate *start, NSDate *end,
                         NSDate *_Nonnull *_Nonnull outStart,
                         NSDate *_Nonnull *_Nonnull outEnd) {
    NSCalendar *cal = [NSCalendar currentCalendar];
    NSDate *startDay = [cal startOfDayForDate:start];
    NSDate *endDay = [cal startOfDayForDate:end ?: start];
    if ([endDay compare:startDay] == NSOrderedAscending) endDay = startDay;
    // 23:59:59 of the last day = (next midnight) - 1s, via calendar units so a
    // 23h/25h DST day still lands on its own last second.
    NSDate *nextMidnight = [cal dateByAddingUnit:NSCalendarUnitDay value:1 toDate:endDay options:0];
    NSDate *endOfDay = [nextMidnight dateByAddingTimeInterval:-1];
    *outStart = startDay;
    *outEnd = endOfDay ?: endDay;
}

// ── JSON output ──

NSDictionary *noff_json_envelope(NSString *tool, NSString *action, id data) {
    return @{
        @"ok": @YES,
        @"tool": tool,
        @"action": action,
        @"data": data ?: [NSNull null],
        @"timestamp": noff_format_date([NSDate date]),
    };
}

NSDictionary *noff_json_error(NSString *tool, NSString *action,
                               NSString *code, NSString *message) {
    return @{
        @"ok": @NO,
        @"tool": tool,
        @"action": action,
        @"error": @{
            @"code": code,
            @"message": message,
        },
        @"timestamp": noff_format_date([NSDate date]),
    };
}

void noff_emit_json(int fd, NSDictionary *dict, BOOL compact, BOOL quiet) {
    id output = dict;
    if (quiet) {
        // In quiet mode, emit only the "data" field for success, or "error" for failure
        if ([dict[@"ok"] boolValue]) {
            output = dict[@"data"];
        } else {
            output = dict[@"error"];
        }
    }

    if (!output || output == [NSNull null]) {
        dprintf(fd, "{}\n");
        return;
    }

    NSJSONWritingOptions opts = 0;
    if (!compact) {
        opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
    }

    NSError *err = nil;
    NSData *json = nil;
    @try {
        json = [NSJSONSerialization dataWithJSONObject:output options:opts error:&err];
    } @catch (NSException *e) {
        NSLog(@"NativeOffloads: JSON serialization exception: %@", e.reason);
    }
    if (!json) {
        dprintf(fd, "{\"error\":\"json_serialization_failed\"}\n");
        return;
    }

    NSString *str = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    dprintf(fd, "%s\n", str.UTF8String);
}

// ── Help output ──

void noff_emit_help(int stderr_fd, NSString *helpText) {
    dprintf(stderr_fd, "%s\n", helpText.UTF8String);
}

// ── Main thread dispatch ──

id _Nullable noff_dispatch_main_sync(id _Nullable (^_Nonnull block)(void)) {
    if ([NSThread isMainThread]) {
        return block();
    }
    __block id result = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        result = block();
    });
    return result;
}

// BEGIN NoffRunSerialized
int noff_run_serialized(NSLock *lock, NSTimeInterval maxWait,
                        NSString *tool, NSString *action,
                        int stdout_fd, BOOL compact, BOOL quiet,
                        NSString *busyMessage,
                        int (^body)(void)) {
    NSDate *start = [NSDate date];
    if (![lock lockBeforeDate:[NSDate dateWithTimeIntervalSinceNow:maxWait]]) {
        NSLog(@"NativeOffloads: %@ %@ gave up after %.0fs waiting for another %@ command", tool, action, maxWait, tool);
        noff_emit_json(stdout_fd, noff_json_error(tool, action, @"busy", busyMessage), compact, quiet);
        return NOFF_EXIT_NOT_AVAILABLE;
    }
    NSTimeInterval waited = -[start timeIntervalSinceNow];
    if (waited > 1.0) {
        NSLog(@"NativeOffloads: %@ %@ waited %.1fs for another %@ command", tool, action, waited, tool);
    }
    @try {
        return body();
    } @finally {
        [lock unlock];
    }
}
// END NoffRunSerialized

id _Nullable noff_dispatch_main_sync_timeout(NSTimeInterval timeoutSeconds,
                                              BOOL *_Nullable timedOut,
                                              id _Nullable (^_Nonnull block)(void)) {
    if (timedOut) *timedOut = NO;
    // Already on main: a bounded wait is impossible (we'd deadlock waiting on
    // ourselves) and also unnecessary — run inline, matching the unbounded variant.
    if ([NSThread isMainThread]) {
        return block();
    }

    // The result box is heap-allocated and captured by BOTH the async block and
    // this frame, so a late-running block after a timeout writes into a still-live
    // object rather than a dead stack slot.
    NSMutableArray *box = [NSMutableArray arrayWithCapacity:1];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        id r = block();
        @synchronized (box) { if (r) [box addObject:r]; }
        dispatch_semaphore_signal(sem);
    });

    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(timeoutSeconds * NSEC_PER_SEC));
    if (dispatch_semaphore_wait(sem, deadline) != 0) {
        if (timedOut) *timedOut = YES;
        return nil;
    }
    @synchronized (box) { return box.firstObject; }
}

// ── Read stdin ──

// ── Guest stub creation ──

void noff_ensure_guest_stub(const char *guest_path) {
    // Ensure parent directories exist (e.g. /usr/local/bin)
    char parent[256];
    strncpy(parent, guest_path, sizeof(parent) - 1);
    parent[sizeof(parent) - 1] = '\0';

    // Walk through the path and mkdir each component
    for (char *p = parent + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            generic_mkdirat(AT_PWD, parent, 0755);
            *p = '/';
        }
    }

    // Create the stub file with execute permission.
    // O_CREAT without O_EXCL: if it already exists, just opens it.
    struct fd *fd = generic_open(guest_path, O_CREAT_ | O_WRONLY_, 0755);
    if (fd && !IS_ERR(fd)) {
        fd_close(fd);
    }
}

// ── Path resolution ──

NSString *_Nullable noff_resolve_host_path(NSString *guestPath) {
    if (guestPath.length == 0) return nil;

    // Idempotence guard [T-offload-double-path-translate]: exec_handler
    // (native_offload.c) translates every absolute-path argv entry
    // guest→host (bind mounts first, then fakefs data root) BEFORE the
    // in-process handler runs, so `--image <path>`-style arguments arrive
    // here already host-side. Re-mapping such a path nests it under the
    // data root a second time (…/data/private/var/…/data/…) and every
    // read/write on it fails with ENOENT. Any path already inside the app
    // sandbox or the shared app-group container is host-side — return it
    // unchanged. Genuine guest paths (constructed strings, stdin-derived
    // paths that never went through argv translation) still fall through
    // to the mapping below.
    NSString *home = NSHomeDirectory();
    NSString *privateHome = [@"/private" stringByAppendingString:home];
    if ([guestPath hasPrefix:home] || [guestPath hasPrefix:privateHome] ||
        [guestPath hasPrefix:@"/var/mobile/Containers/Shared/"] ||
        [guestPath hasPrefix:@"/private/var/mobile/Containers/Shared/"]) {
        return guestPath;
    }

    // Documents/alpine-rootfs/data/ is the fakefs data root
    NSString *documents = MinisDocumentsDirectory();
    NSString *dataRoot = [documents stringByAppendingPathComponent:@"alpine-rootfs/data"];

    // Strip leading "/" from guest path and append to host data root
    NSString *relative = guestPath;
    while ([relative hasPrefix:@"/"]) {
        relative = [relative substringFromIndex:1];
    }
    return [dataRoot stringByAppendingPathComponent:relative];
}

// ── Read stdin ──

NSString *_Nullable noff_read_stdin(int stdin_fd) {
    if (stdin_fd < 0) return nil;

    NSMutableData *data = [NSMutableData data];
    char buf[4096];
    ssize_t n;

    // Use select with a short timeout to check if data is available
    fd_set fds;
    struct timeval tv = { .tv_sec = 0, .tv_usec = 100000 }; // 100ms
    FD_ZERO(&fds);
    FD_SET(stdin_fd, &fds);

    while (select(stdin_fd + 1, &fds, NULL, NULL, &tv) > 0) {
        n = read(stdin_fd, buf, sizeof(buf));
        if (n <= 0) break;
        [data appendBytes:buf length:n];
        if (data.length > 1024 * 1024) break; // 1MB cap

        FD_ZERO(&fds);
        FD_SET(stdin_fd, &fds);
        tv.tv_sec = 0;
        tv.tv_usec = 50000; // 50ms for subsequent reads
    }

    if (data.length == 0) return nil;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

// ── ObjC exception safety ──

BOOL noff_try_objc(void (NS_NOESCAPE ^block)(void)) {
    @try {
        block();
        return YES;
    } @catch (NSException *e) {
        NSLog(@"noff_try_objc: caught ObjC exception: %@ — %@", e.name, e.reason);
        return NO;
    }
}

// ── Calling session ──

uint64_t noff_current_fs_context(void) {
    // `current` is iSH's thread-local task: on the handler's guest thread it is
    // the task that exec'd the offloaded binary.
    if (current == NULL || current->group == NULL) return 0;
    return current->group->fs_context;
}

// ── Platform helpers ──

id noff_image_from_file(NSString *path) {
#if TARGET_OS_IOS
    return [UIImage imageWithContentsOfFile:path];
#else
    return [[NSImage alloc] initWithContentsOfFile:path];
#endif
}

CGSize noff_image_size(id image) {
    return [image size];
}

CGImageRef noff_image_cgimage(id image) {
#if TARGET_OS_IOS
    return ((UIImage *)image).CGImage;
#else
    return [(NSImage *)image CGImageForProposedRect:NULL context:nil hints:nil];
#endif
}

NSData *noff_image_jpeg(id image, CGFloat quality) {
#if TARGET_OS_IOS
    return UIImageJPEGRepresentation((UIImage *)image, quality);
#else
    CGImageRef cg = noff_image_cgimage(image);
    if (!cg) return nil;
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:cg];
    return [rep representationUsingType:NSBitmapImageFileTypeJPEG
                             properties:@{NSImageCompressionFactor: @(quality)}];
#endif
}

void noff_cgcolor_rgba(CGColorRef color, CGFloat *r, CGFloat *g, CGFloat *b, CGFloat *a) {
#if TARGET_OS_IOS
    [[UIColor colorWithCGColor:color] getRed:r green:g blue:b alpha:a];
#else
    if (!color) return;
    NSColor *c = [[NSColor colorWithCGColor:color] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    [c getRed:r green:g blue:b alpha:a];
#endif
}

BOOL noff_location_status_authorized(int status) {
#if TARGET_OS_IOS
    return status == kCLAuthorizationStatusAuthorizedWhenInUse || status == kCLAuthorizationStatusAuthorizedAlways;
#else
    return status == kCLAuthorizationStatusAuthorizedAlways;
#endif
}

NSString *noff_app_settings_url(void) {
#if TARGET_OS_IOS
    return UIApplicationOpenSettingsURLString;
#else
    return @"x-apple.systempreferences:";
#endif
}

void noff_open_url(NSURL *url, void (^completion)(BOOL opened)) {
#if TARGET_OS_IOS
    [UIApplication.sharedApplication openURL:url options:@{} completionHandler:completion];
#else
    completion([NSWorkspace.sharedWorkspace openURL:url]);
#endif
}

// ── Commands this platform does not offer ──

static int noff_unavailable_handler(int argc, char **argv, int stdin_fd, int stdout_fd, int stderr_fd) {
    @autoreleasepool {
        NSString *tool = argc > 0 ? [@(argv[0]) lastPathComponent] : @"command";
        NSString *action = noff_get_subcommand(argc, argv) ?: @"unknown";
        NSString *message = [NSString stringWithFormat:@"%@ is not available on this device.", tool];
        noff_emit_json(stdout_fd, noff_json_error(tool, action, NOFF_ERR_NOT_AVAILABLE, message),
                       noff_has_flag(argc, argv, "--compact"), NO);
        return NOFF_EXIT_NOT_AVAILABLE;
    }
}

void noff_register_unavailable(const char *guest_name, const char *stub_path) {
    int err = native_offload_add_handler(guest_name, noff_unavailable_handler);
    if (err == 0 && stub_path) noff_ensure_guest_stub(stub_path);
    NSLog(@"NativeOffloads: %s registered as not available (err=%d)", guest_name, err);
}
