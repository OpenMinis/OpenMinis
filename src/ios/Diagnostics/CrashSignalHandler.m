#import "CrashSignalHandler.h"
#import "MinisAppDirectories.h"
#import "CrashSignalPolicy.h"

#import <dlfcn.h>
#import <execinfo.h>
#import <fcntl.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <pthread.h>
#import <signal.h>
#import <string.h>
#import <sys/time.h>
#import <unistd.h>
#import <stdatomic.h>
#import <TargetConditionals.h>

// [FEAT-261027-15] iSH's diagnostic probes (deps/ish kernel/diag.h). Built in
// only when the headers and libraries in deps/ come from an iSH that has
// them; without, the calls below compile to nothing.
// [FIX-261030-07][FIX-261030-08] iOS device only. The header's presence says
// nothing about the libish a target links: every target sees the same
// deps/include, but MinisMac links deps/libs/macosx/libish.a (from
// deps/ish-macos) and the simulator deps/libs/iphonesimulator/libish.a, and
// both are gitignored local builds that need not have ish_diag_* - the link
// failed on each. Only deps/libs/libish.a (iphoneos) is rebuilt with them.
#if __has_include("kernel/diag.h") && TARGET_OS_IOS && !TARGET_OS_SIMULATOR && !TARGET_OS_MACCATALYST
#include "kernel/diag.h"
#define MINIS_ISH_DIAG 1
#else
#define MINIS_ISH_DIAG 0
#endif


#pragma mark - Async-signal-safe helpers

static char g_crashStackPath[1024] = {0};
/// [T-crash-signal-refault] Opened at install time so the handler never has to
/// open() anything: the minimal crash context goes here with write() only.
static int g_contextFd = -1;
static volatile sig_atomic_t g_handlingSignal = 0;
static volatile sig_atomic_t g_handlingException = 0;


// Async-signal-safe integer-to-string (decimal). Returns pointer into buf.
static char *itoa_safe(unsigned long val, char *buf, size_t bufLen) {
    char *p = buf + bufLen - 1;
    *p = '\0';
    if (val == 0) { *--p = '0'; return p; }
    while (val > 0 && p > buf) {
        *--p = '0' + (val % 10);
        val /= 10;
    }
    return p;
}

// Async-signal-safe hex-to-string. Returns pointer into buf.
static char *htoa_safe(uintptr_t val, char *buf, size_t bufLen) {
    static const char hex[] = "0123456789abcdef";
    char *p = buf + bufLen - 1;
    *p = '\0';
    if (val == 0) { *--p = '0'; return p; }
    while (val > 0 && p > buf) {
        *--p = hex[val & 0xf];
        val >>= 4;
    }
    *--p = 'x';
    *--p = '0';
    return p;
}

static void write_str(int fd, const char *s) {
    if (s) write(fd, s, strlen(s));
}

#pragma mark - Stack capture + write (async-signal-safe)

static void capture_and_write_stack(int sig) {
    if (g_crashStackPath[0] == '\0') return;

    // O_EXCL: if the exception handler already wrote this file (NSException
    // → abort → SIGABRT), keep the richer exception report instead of
    // overwriting it with just a signal stack.
    int fd = open(g_crashStackPath, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (fd < 0) {
        // File exists (from exception handler) — append signal info instead.
        fd = open(g_crashStackPath, O_WRONLY | O_APPEND);
    }
    if (fd < 0) return;

    // Signal name
    const char *sigName = "UNKNOWN";
    switch (sig) {
        case SIGABRT: sigName = "SIGABRT"; break;
        case SIGSEGV: sigName = "SIGSEGV"; break;
        case SIGBUS:  sigName = "SIGBUS"; break;
        case SIGTRAP: sigName = "SIGTRAP"; break;
        case SIGFPE:  sigName = "SIGFPE"; break;
        case SIGILL:  sigName = "SIGILL"; break;
    }
    write_str(fd, "Signal: ");
    write_str(fd, sigName);
    write_str(fd, "\n");

    // backtrace() is NOT strictly async-signal-safe per POSIX, but it is
    // safe on Darwin (Apple's implementation uses frame-pointer walking,
    // no malloc). All major iOS crash reporters (PLCrashReporter, KSCrash)
    // use it in signal handlers.
    void *frames[64];
    int count = backtrace(frames, 64);

    char numBuf[24];
    for (int i = 0; i < count; i++) {
        // Frame index
        char *idx = itoa_safe(i, numBuf, sizeof(numBuf));
        write_str(fd, "  #");
        write_str(fd, idx);
        write_str(fd, " ");

        // dladdr for image name + offset (safe in signal handler on Darwin)
        Dl_info info;
        if (dladdr(frames[i], &info) != 0) {
            const char *img = "?";
            if (info.dli_fname) {
                const char *slash = strrchr(info.dli_fname, '/');
                img = slash ? slash + 1 : info.dli_fname;
            }
            write_str(fd, img);
            write_str(fd, " +");
            if (info.dli_fbase) {
                uintptr_t off = (uintptr_t)frames[i] - (uintptr_t)info.dli_fbase;
                char *hex = htoa_safe(off, numBuf, sizeof(numBuf));
                write_str(fd, hex);
            } else {
                write_str(fd, "?");
            }
            if (info.dli_sname) {
                write_str(fd, " ");
                write_str(fd, info.dli_sname);
            }
        } else {
            char *hex = htoa_safe((uintptr_t)frames[i], numBuf, sizeof(numBuf));
            write_str(fd, hex);
        }
        write_str(fd, "\n");
    }

    close(fd);
}

#pragma mark - Minimal context (async-signal-safe)

static const char *signal_name(int sig) {
    switch (sig) {
        case SIGABRT: return "SIGABRT";
        case SIGSEGV: return "SIGSEGV";
        case SIGBUS:  return "SIGBUS";
        case SIGTRAP: return "SIGTRAP";
        case SIGFPE:  return "SIGFPE";
        case SIGILL:  return "SIGILL";
        default:      return "SIG?";
    }
}

/// [T-crash-signal-refault] One line of fixed fields, written with write() to
/// the fd opened at install time - no malloc, no ObjC/Swift, no stdio. It
/// survives even when the system report loses the fault (e.g. a re-raised
/// signal), and the next launch folds it into the crash report.
static int ctx_fd(void);
static void write_context(int sig, siginfo_t *info, void *ucontext, const char *via) {
    int fd = ctx_fd();
    if (fd < 0) return;
    char num[24];
    write_str(fd, "signal=");
    write_str(fd, signal_name(sig));
    write_str(fd, " sig=");
    write_str(fd, itoa_safe((unsigned long)sig, num, sizeof(num)));
    write_str(fd, " si_code=");
    write_str(fd, htoa_safe(info ? (uintptr_t)(unsigned int)info->si_code : 0, num, sizeof(num)));
    write_str(fd, " si_addr=");
    write_str(fd, htoa_safe(info ? (uintptr_t)info->si_addr : 0, num, sizeof(num)));
    write_str(fd, " sync_fault=");
    write_str(fd, minis_signal_is_synchronous_fault(sig, info, ucontext) ? "1" : "0");
#if defined(__arm64__)
    if (ucontext) {
        ucontext_t *uc = (ucontext_t *)ucontext;
        if (uc->uc_mcontext) {
            write_str(fd, " pc=");
            write_str(fd, htoa_safe((uintptr_t)__darwin_arm_thread_state64_get_pc(uc->uc_mcontext->__ss), num, sizeof(num)));
            write_str(fd, " lr=");
            write_str(fd, htoa_safe((uintptr_t)__darwin_arm_thread_state64_get_lr(uc->uc_mcontext->__ss), num, sizeof(num)));
            write_str(fd, " sp=");
            write_str(fd, htoa_safe((uintptr_t)__darwin_arm_thread_state64_get_sp(uc->uc_mcontext->__ss), num, sizeof(num)));
            write_str(fd, " fp=");
            write_str(fd, htoa_safe((uintptr_t)__darwin_arm_thread_state64_get_fp(uc->uc_mcontext->__ss), num, sizeof(num)));
            write_str(fd, " far=");
            write_str(fd, htoa_safe((uintptr_t)uc->uc_mcontext->__es.__far, num, sizeof(num)));
            write_str(fd, " esr=");
            write_str(fd, htoa_safe((uintptr_t)uc->uc_mcontext->__es.__esr, num, sizeof(num)));
        }
    }
#endif
    uint64_t tid = 0;
    pthread_threadid_np(NULL, &tid);
    write_str(fd, " thread=");
    write_str(fd, itoa_safe((unsigned long)tid, num, sizeof(num)));
    write_str(fd, " main=");
    write_str(fd, pthread_main_np() ? "1" : "0");
    struct timeval tv;
    gettimeofday(&tv, NULL);
    write_str(fd, " time=");
    write_str(fd, itoa_safe((unsigned long)tv.tv_sec, num, sizeof(num)));
    write_str(fd, ".");
    char ms[4] = { (char)('0' + (tv.tv_usec / 100000) % 10), (char)('0' + (tv.tv_usec / 10000) % 10),
                   (char)('0' + (tv.tv_usec / 1000) % 10), 0 };
    write_str(fd, ms);
    write_str(fd, " via=");
    write_str(fd, via);
    write_str(fd, "\n");
}

/// [FEAT-261027-20] LLM streaming session pool counters, see the header.
static _Atomic int64_t g_netpool[MinisNetPoolCounterCount];
static const char *const g_netpoolNames[MinisNetPoolCounterCount] = {
    "acq", "hit", "new", "ev_gen", "ev_idle", "ev_life", "ev_fail", "ev_all",
    "retry", "retry_ok", "req_ok", "req_fail", "req_cancel", "size", "inuse",
};

void minis_netpool_add(MinisNetPoolCounter counter, int64_t delta) {
    if (counter < 0 || counter >= MinisNetPoolCounterCount) return;
    atomic_fetch_add_explicit(&g_netpool[counter], delta, memory_order_relaxed);
}

void minis_netpool_set(MinisNetPoolCounter counter, int64_t value) {
    if (counter < 0 || counter >= MinisNetPoolCounterCount) return;
    atomic_store_explicit(&g_netpool[counter], value, memory_order_relaxed);
}

NSString *minis_netpool_counters(void) {
    NSMutableString *text = [NSMutableString string];
    for (int i = 0; i < MinisNetPoolCounterCount; i++) {
        long long v = atomic_load_explicit(&g_netpool[i], memory_order_relaxed);
        [text appendFormat:@"%s%s=%lld", i ? " " : "", g_netpoolNames[i], v];
    }
    return text;
}

/// One line, async-signal-safe (atomic loads, a stack buffer, write()).
static void write_netpool(int fd) {
    if (fd < 0) return;
    char num[32];
    write_str(fd, "[net-pool]");
    for (int i = 0; i < MinisNetPoolCounterCount; i++) {
        long long v = atomic_load_explicit(&g_netpool[i], memory_order_relaxed);
        write_str(fd, " ");
        write_str(fd, g_netpoolNames[i]);
        write_str(fd, v < 0 ? "=-" : "=");
        write_str(fd, itoa_safe((unsigned long) (v < 0 ? -v : v), num, sizeof(num)));
    }
    write_str(fd, "\n");
}

// BEGIN NetPoolFailRing
/// [FEAT-261030-03] The last kNetFailSlots failed LLM requests, for the crash
/// context: the recurring BoringSSL teardown abort runs on Network.framework's
/// queue with no app frame, and the counters alone could not say which
/// requests had failed just before or on which session. Static memory, so the
/// handler reads it with plain loads and write() only. Each slot carries a
/// sequence number that is odd while its writer copies the fields; a slot the
/// handler catches mid-write, or that changed under it, is written with
/// torn=1 rather than dropped.
enum { kNetFailSlots = 8, kNetFailErrLen = 16 };
typedef struct {
    _Atomic uint32_t seq;   // 0 = never written
    uint32_t req;
    int32_t attempt;
    int32_t uses;
    int32_t ageMs;
    int32_t totalMs;
    uint32_t session;
    uint8_t reused;
    uint8_t pooled;
    int64_t timeSec;
    char err[kNetFailErrLen];
} NetFailSlot;
static NetFailSlot g_netFails[kNetFailSlots];
static _Atomic uint64_t g_netFailCount;

void minis_netpool_note_fail(uint32_t req, int32_t attempt, const char *err, BOOL reused, int32_t uses,
                             int32_t ageMs, int32_t totalMs, BOOL pooled, uint32_t session) {
    uint64_t n = atomic_fetch_add_explicit(&g_netFailCount, 1, memory_order_relaxed);
    NetFailSlot *s = &g_netFails[n % kNetFailSlots];
    uint32_t seq = atomic_load_explicit(&s->seq, memory_order_relaxed);
    uint32_t begin = (seq & 1) ? seq + 2 : seq + 1;   // odd: being written
    atomic_store_explicit(&s->seq, begin, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    s->req = req;
    s->attempt = attempt;
    s->uses = uses;
    s->ageMs = ageMs;
    s->totalMs = totalMs;
    s->session = session;
    s->reused = reused ? 1 : 0;
    s->pooled = pooled ? 1 : 0;
    s->timeSec = (int64_t)time(NULL);
    strlcpy(s->err, err ? err : "-", sizeof(s->err));
    atomic_store_explicit(&s->seq, begin + 1, memory_order_release);
}

/// Lower-case hex without a prefix, at least `width` digits. Async-signal-safe.
static char *hex_safe(uint32_t val, int width, char *buf, size_t bufLen) {
    static const char hex[] = "0123456789abcdef";
    char *p = buf + bufLen - 1;
    *p = '\0';
    int digits = 0;
    while ((val > 0 || digits < width) && p > buf) {
        *--p = hex[val & 0xf];
        val >>= 4;
        digits++;
    }
    return p;
}

/// "63.25" from milliseconds. Async-signal-safe.
static void write_ms_as_secs(int fd, int32_t ms) {
    char num[24];
    if (ms < 0) { write_str(fd, "-"); return; }
    write_str(fd, itoa_safe((unsigned long)(ms / 1000), num, sizeof(num)));
    char frac[4] = { '.', (char)('0' + (ms % 1000) / 100), (char)('0' + (ms % 100) / 10), 0 };
    write_str(fd, frac);
}

/// "[net-fail] n=<total> shown=<k>", then one line per kept failure, oldest
/// first. Async-signal-safe (atomic loads, stack buffers, write()).
static void write_netpool_fails(int fd) {
    if (fd < 0) return;
    char num[32];
    uint64_t total = atomic_load_explicit(&g_netFailCount, memory_order_acquire);
    uint64_t first = total > kNetFailSlots ? total - kNetFailSlots : 0;
    write_str(fd, "[net-fail] n=");
    write_str(fd, itoa_safe((unsigned long)total, num, sizeof(num)));
    write_str(fd, " shown=");
    write_str(fd, itoa_safe((unsigned long)(total - first), num, sizeof(num)));
    write_str(fd, "\n");
    for (uint64_t i = first; i < total; i++) {
        NetFailSlot *s = &g_netFails[i % kNetFailSlots];
        uint32_t s1 = atomic_load_explicit(&s->seq, memory_order_acquire);
        if (s1 == 0) continue;
        NetFailSlot copy;
        copy.req = s->req;
        copy.attempt = s->attempt;
        copy.uses = s->uses;
        copy.ageMs = s->ageMs;
        copy.totalMs = s->totalMs;
        copy.session = s->session;
        copy.reused = s->reused;
        copy.pooled = s->pooled;
        copy.timeSec = s->timeSec;
        memcpy(copy.err, s->err, sizeof(copy.err));
        copy.err[kNetFailErrLen - 1] = '\0';
        atomic_thread_fence(memory_order_acquire);
        uint32_t s2 = atomic_load_explicit(&s->seq, memory_order_relaxed);
        int torn = (s1 & 1) || s1 != s2;
        write_str(fd, "[net-fail] time=");
        write_str(fd, itoa_safe((unsigned long)(copy.timeSec < 0 ? 0 : copy.timeSec), num, sizeof(num)));
        write_str(fd, " req=");
        write_str(fd, hex_safe(copy.req, 4, num, sizeof(num)));
        write_str(fd, " try=");
        write_str(fd, itoa_safe((unsigned long)(copy.attempt < 0 ? 0 : copy.attempt), num, sizeof(num)));
        write_str(fd, " err=");
        write_str(fd, copy.err);
        write_str(fd, copy.reused ? " sess=reuse uses=" : " sess=new uses=");
        write_str(fd, itoa_safe((unsigned long)(copy.uses < 0 ? 0 : copy.uses), num, sizeof(num)));
        write_str(fd, " age=");
        write_ms_as_secs(fd, copy.ageMs);
        write_str(fd, " total=");
        write_ms_as_secs(fd, copy.totalMs);
        write_str(fd, copy.pooled ? " pooled=1 s=" : " pooled=0 s=");
        write_str(fd, hex_safe(copy.session, 6, num, sizeof(num)));
        write_str(fd, torn ? " torn=1\n" : " torn=0\n");
    }
}
// END NetPoolFailRing

// BEGIN DiagCore (PC0DiagTests compiles this block)
// [FEAT-261107-03] INV-261107-03: the PC=0 crash (NO_CRASH_STACK) and the
// BoringSSL teardown abort look like one memory wipe seen from two sides - a
// stale `OPENSSL_free` that cleanses foreign memory (H1), or a wild write from
// the iSH side (H2). The next crash must say which. Everything here is state
// the app keeps current and the crash handler only READS: canaries in the
// app's static data and the main image's TLV descriptors, a ring of recent
// network teardowns, the network environment, a few gauges, and - only in
// the handler - the registers, the thread and which region the fault address
// lies in. No malloc, no lock, no ObjC or Swift on the handler's path; the
// registry lives on its own page, read-only once sealed, so a wipe of __DATA
// cannot erase the record of what was there.
#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach/mach_time.h>
#include <sys/mman.h>

/// [INV-261110-02] A signal altstack for the CALLING thread, unless it has
/// one already. Without it a main-thread stack overflow (the iPad iOS 16
/// SwiftUI PropertyList release recursion) gives the kernel nowhere to put
/// the signal frame: no handler runs, no crash record, and the next launch
/// files "FOREGROUND CRASH (SIGKILL)". The main thread used to get one only
/// when iSH booted on it (install_jit_crash_handler, lazily, on the first
/// chat). Same shape as iSH's jit_altstack_alloc: its own mapping with a
/// PROT_NONE guard page on each side, so an overrun faults at its own
/// address instead of writing over a neighbour. iSH keeps an altstack a
/// thread already has, so the two never replace each other.
/// Returns 1 installed, 2 the thread already had one, 0 failed.
static int diag_thread_altstack_install(size_t size) {
    stack_t old;
    if (sigaltstack(NULL, &old) == 0 && !(old.ss_flags & SS_DISABLE) && old.ss_sp != NULL) return 2;
    size_t page = (size_t)getpagesize();
    size = (size + page - 1) & ~(page - 1);
    size_t total = size + 2 * page;
    char *base = mmap(NULL, total, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (base == MAP_FAILED) return 0;
    if (mprotect(base, page, PROT_NONE) != 0 || mprotect(base + page + size, page, PROT_NONE) != 0) {
        munmap(base, total);
        return 0;
    }
    stack_t ss = { .ss_sp = base + page, .ss_size = size, .ss_flags = 0 };
    if (sigaltstack(&ss, NULL) != 0) {
        munmap(base, total);
        return 0;
    }
    return 1;
}

/// Where a writer puts text: an fd (the crash handler) or a buffer (the app).
typedef struct { int fd; char *buf; size_t cap; size_t len; } DiagOut;

static void out_str(DiagOut *o, const char *s) {
    if (!s) return;
    size_t n = strlen(s);
    if (o->fd >= 0) { write(o->fd, s, n); return; }
    if (!o->buf || o->cap == 0 || o->len + 1 >= o->cap) return;
    size_t room = o->cap - 1 - o->len;
    if (n > room) n = room;
    memcpy(o->buf + o->len, s, n);
    o->len += n;
    o->buf[o->len] = '\0';
}
static void out_hex(DiagOut *o, uintptr_t v) { char b[24]; out_str(o, htoa_safe(v, b, sizeof(b))); }
static void out_dec(DiagOut *o, long long v) {
    char b[24];
    if (v < 0) { out_str(o, "-"); v = -v; }
    out_str(o, itoa_safe((unsigned long)v, b, sizeof(b)));
}
static void out_hex16(DiagOut *o, uint64_t v) {
    static const char hex[] = "0123456789abcdef";
    char b[17];
    for (int i = 15; i >= 0; i--) { b[i] = hex[v & 0xf]; v >>= 4; }
    b[16] = '\0';
    out_str(o, b);
}
/// Copy at most `max` bytes of `s`, stopping at a NUL, newline or a byte
/// outside printable ASCII (a wiped or garbage string must not run on).
static void out_bounded(DiagOut *o, const char *s, size_t max) {
    char b[128];
    size_t n = 0;
    if (s) {
        while (n < max && n < sizeof(b) - 1) {
            unsigned char c = (unsigned char)s[n];
            if (c == 0 || c == '\n' || c < 0x20 || c > 0x7e) break;
            b[n] = (char)c;
            n++;
        }
    }
    b[n] = '\0';
    out_str(o, n ? b : "-");
}

// -- Gauges

static _Atomic int64_t g_diagGauges[MinisDiagGaugeCount];
static const char *const g_diagGaugeNames[MinisDiagGaugeCount] = {
    "gate_depth", "url_tasks", "app", "ish_booted", "ish_procs", "shell_off", "guard_pages",
    "guard_mode", "guard_hits_24h",
    "path_ms", "path_f60", "gate_run_ms", "teardown_ms",
    "anth_sessions", "anth_reuse_off",
    "txn_len", "txn_len_max", "txn_turn_max", "txn_site",
};

void minis_diag_gauge_set(MinisDiagGauge gauge, int64_t value) {
    if (gauge < 0 || gauge >= MinisDiagGaugeCount) return;
    atomic_store_explicit(&g_diagGauges[gauge], value, memory_order_relaxed);
}

/// "[gauges] gate_depth=0 url_tasks=2 app=3 ish_booted=1 ish_procs=4 shell_off=0"
static void out_gauges(DiagOut *o) {
    out_str(o, "[gauges]");
    for (int i = 0; i < MinisDiagGaugeCount; i++) {
        out_str(o, " ");
        out_str(o, g_diagGaugeNames[i]);
        out_str(o, "=");
        out_dec(o, (long long)atomic_load_explicit(&g_diagGauges[i], memory_order_relaxed));
    }
    out_str(o, "\n");
}

// -- Network environment (one seqlocked line)

enum { kDiagEnvLen = 128 };
static struct {
    _Atomic uint32_t seq;
    int64_t timeSec;
    char text[kDiagEnvLen];
} g_diagEnv;

void minis_diag_set_net_env(const char *line) {
    uint32_t seq = atomic_load_explicit(&g_diagEnv.seq, memory_order_relaxed);
    uint32_t begin = (seq & 1) ? seq + 2 : seq + 1;
    atomic_store_explicit(&g_diagEnv.seq, begin, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    g_diagEnv.timeSec = (int64_t)time(NULL);
    strlcpy(g_diagEnv.text, line ? line : "-", sizeof(g_diagEnv.text));
    atomic_store_explicit(&g_diagEnv.seq, begin + 1, memory_order_release);
}

/// "[net-env] time=<unix s> torn=0 <summary>" or "[net-env] none".
static void out_net_env(DiagOut *o) {
    uint32_t s1 = atomic_load_explicit(&g_diagEnv.seq, memory_order_acquire);
    if (s1 == 0) { out_str(o, "[net-env] none\n"); return; }
    char text[kDiagEnvLen];
    memcpy(text, g_diagEnv.text, sizeof(text));
    text[kDiagEnvLen - 1] = '\0';
    int64_t t = g_diagEnv.timeSec;
    atomic_thread_fence(memory_order_acquire);
    uint32_t s2 = atomic_load_explicit(&g_diagEnv.seq, memory_order_relaxed);
    out_str(o, "[net-env] time=");
    out_dec(o, t < 0 ? 0 : t);
    out_str(o, ((s1 & 1) || s1 != s2) ? " torn=1 " : " torn=0 ");
    out_bounded(o, text, kDiagEnvLen - 1);
    out_str(o, "\n");
}

// -- Ring of recent network teardown / cancel / failure events

enum { kDiagEvSlots = 32, kDiagEvLen = 120 };
typedef struct {
    _Atomic uint32_t seq;   // 0 = never written, odd = being written
    int64_t timeMs;         // Unix ms
    char text[kDiagEvLen];
} DiagEvSlot;
static DiagEvSlot g_diagEv[kDiagEvSlots];
static _Atomic uint64_t g_diagEvCount;

void minis_diag_net_event(const char *line) {
    uint64_t n = atomic_fetch_add_explicit(&g_diagEvCount, 1, memory_order_relaxed);
    DiagEvSlot *s = &g_diagEv[n % kDiagEvSlots];
    uint32_t seq = atomic_load_explicit(&s->seq, memory_order_relaxed);
    uint32_t begin = (seq & 1) ? seq + 2 : seq + 1;
    atomic_store_explicit(&s->seq, begin, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    struct timeval tv;
    gettimeofday(&tv, NULL);
    s->timeMs = (int64_t)tv.tv_sec * 1000 + tv.tv_usec / 1000;
    strlcpy(s->text, line ? line : "-", sizeof(s->text));
    atomic_store_explicit(&s->seq, begin + 1, memory_order_release);
}

/// "[net-ev] n=<total> shown=<k>", then "[net-ev] t=<s>.<ms> torn=0 <text>"
/// oldest first.
static void out_net_events(DiagOut *o) {
    uint64_t total = atomic_load_explicit(&g_diagEvCount, memory_order_acquire);
    uint64_t first = total > kDiagEvSlots ? total - kDiagEvSlots : 0;
    out_str(o, "[net-ev] n=");
    out_dec(o, (long long)total);
    out_str(o, " shown=");
    out_dec(o, (long long)(total - first));
    out_str(o, "\n");
    for (uint64_t i = first; i < total; i++) {
        DiagEvSlot *s = &g_diagEv[i % kDiagEvSlots];
        uint32_t s1 = atomic_load_explicit(&s->seq, memory_order_acquire);
        if (s1 == 0) continue;
        char text[kDiagEvLen];
        memcpy(text, s->text, sizeof(text));
        text[kDiagEvLen - 1] = '\0';
        int64_t t = s->timeMs;
        atomic_thread_fence(memory_order_acquire);
        uint32_t s2 = atomic_load_explicit(&s->seq, memory_order_relaxed);
        if (t < 0) t = 0;
        out_str(o, "[net-ev] t=");
        out_dec(o, t / 1000);
        char ms[5] = { '.', (char)('0' + (t % 1000) / 100), (char)('0' + (t % 100) / 10), (char)('0' + t % 10), 0 };
        out_str(o, ms);
        out_str(o, ((s1 & 1) || s1 != s2) ? " torn=1 " : " torn=0 ");
        out_bounded(o, text, kDiagEvLen - 1);
        out_str(o, "\n");
    }
}

// -- Canary registry: its own page, read-only once sealed

enum { kCanaryMax = 24, kCanaryNameLen = 20, kDiagRanges = 8 };
#define kDiagRegMagic 0x4d494e4953524547ULL   /* "MINISREG" */
typedef struct {
    volatile MinisCanary *at;
    uint64_t magic;
    char name[kCanaryNameLen];
} CanaryEntry;
typedef struct {
    uintptr_t lo, hi;
    char name[16];
} DiagRange;
typedef struct {
    uint64_t magic;
    uint32_t count;
    uint32_t sealed;
    CanaryEntry e[kCanaryMax];
    /// The main image's TLV descriptors ({thunk, key, offset}, 24 bytes each).
    uintptr_t tlvStart;
    uint32_t tlvCount;
    uintptr_t tlvThunk;
    uintptr_t slide;
    DiagRange ranges[kDiagRanges];
    uint32_t nranges;
    int ctxFd;
    uint64_t sealedAt;      // mach_absolute_time
    uint32_t tbNumer, tbDenom;
    /// [FEAT-261107-04] Read-only guard pages.
    struct { uintptr_t lo, hi; char name[16]; uint8_t armed; } guards[4];
    uint32_t nguards;
    uint32_t guardsArmed;
    /// [FEAT-261107-07] The fail-safe: where guard hits are counted, this
    /// build's name, and (when they were switched off) why.
    int guardHitsFd;
    char build[40];
    char guardReport[192];
} DiagReg;

// -- [FEAT-261107-07] Guard page fail-safe
//
// A guard page hit ends the app at the write; if that write is ordinary code
// running at every launch, Minis could no longer start, and testers cannot
// reach the switch. So the crash handler counts guard page hits (and only
// those) in a small file, and the next launch reads it BEFORE the pages are
// made read-only: two hits within 24 h, or one hit within 10 s of launch
// (a launch crash loop), keeps the pages off for this build. A new build
// starts over; the user can turn them back on in Crash Diagnostics.
enum { kGuardHitSlots = 4, kGuardBuildLen = 40, kGuardFrames = 8 };
#define kGuardHitMagic 0x4d475244u   /* "MGRD" */
typedef struct {
    uint32_t magic, version;
    char build[kGuardBuildLen];
    uint32_t total;                       // hits recorded with this build
    int64_t timeSec[kGuardHitSlots];      // Unix seconds, newest first, 0 = empty
    int64_t sinceLaunchMs[kGuardHitSlots];
    char lastName[16];
    uint64_t lastOff;
    uint64_t lastFrames[kGuardFrames];    // image addresses (main-image slide removed)
    uint32_t nFrames;
} GuardHitFile;

/// The rule, kept here so it can be tested on its own. Returns 0 (keep the
/// pages on), 1 (two hits within 24 h) or 2 (a recent hit within 10 s of its
/// launch); `recent` gets the hits of the last 24 h. A record of another
/// build, or none, never switches them off.
static int guard_auto_off_reason(const GuardHitFile *f, const char *build, int64_t now, uint32_t *recent) {
    if (recent) *recent = 0;
    if (!f || f->magic != kGuardHitMagic || !build || strncmp(f->build, build, kGuardBuildLen) != 0) return 0;
    uint32_t n = 0;
    int early = 0;
    for (int i = 0; i < kGuardHitSlots; i++) {
        int64_t t = f->timeSec[i];
        if (t <= 0 || now - t > 86400 || t - now > 3600) continue;   // empty, older than 24 h, or a clock far ahead
        n++;
        if (f->sinceLaunchMs[i] >= 0 && f->sinceLaunchMs[i] <= 10000) early = 1;
    }
    if (recent) *recent = n;
    if (n >= 2) return 1;
    if (n >= 1 && early) return 2;
    return 0;
}

/// The main image's LC_UUID as 32 hex digits: a new build, a new value. Read
/// from the loaded header (no Info.plist parse, which this early at launch
/// would be the first and cost far more than the rest of the fail-safe).
static void main_image_uuid_hex(char *out, size_t cap) {
    static const char hex[] = "0123456789abcdef";
    if (cap) out[0] = '\0';
    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!mh || cap < 33) return;
    const uint8_t *p = (const uint8_t *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_UUID) {
            const uint8_t *u = ((const struct uuid_command *)lc)->uuid;
            for (int k = 0; k < 16; k++) { out[2 * k] = hex[u[k] >> 4]; out[2 * k + 1] = hex[u[k] & 0xf]; }
            out[32] = '\0';
            return;
        }
        p += lc->cmdsize;
    }
}

static int guard_hits_read(int fd, GuardHitFile *f) {
    if (fd < 0 || !f) return 0;
    ssize_t n = pread(fd, f, sizeof(*f), 0);
    return n == (ssize_t)sizeof(*f) && f->magic == kGuardHitMagic && f->version == 2;
}

/// "reason=two_hits_24h hits_24h=2 total=3 last=bss+0x10 frames=0x...,0x..."
static void guard_report_text(char *buf, size_t cap, int reason, uint32_t recent, const GuardHitFile *f) {
    DiagOut o = { -1, buf, cap, 0 };
    if (cap) buf[0] = '\0';
    out_str(&o, reason == 1 ? "reason=two_hits_24h" : "reason=hit_within_10s_of_launch");
    out_str(&o, " hits_24h=");
    out_dec(&o, recent);
    out_str(&o, " total=");
    out_dec(&o, f->total);
    out_str(&o, " last=");
    out_bounded(&o, f->lastName, 15);
    out_str(&o, "+");
    out_hex(&o, (uintptr_t)f->lastOff);
    out_str(&o, " frames=");
    for (uint32_t i = 0; i < f->nFrames && i < kGuardFrames; i++) {
        if (i) out_str(&o, ",");
        out_hex(&o, (uintptr_t)f->lastFrames[i]);
    }
}

/// Two copies of the page's address in two sections: if one is wiped the
/// other still finds it, and a mismatch is itself reported.
static DiagReg *g_diagRegA;
__attribute__((section("__DATA,__mcanary"), used)) static DiagReg *volatile g_diagRegB;
/// Four canaries in a section of their own (the linker places it; the report
/// gives each canary's address so where it landed is known).
__attribute__((section("__DATA,__mcanary"), used)) static volatile MinisCanary g_sectCanary[4] = {
    { MINIS_CANARY_MAGIC(90), ~MINIS_CANARY_MAGIC(90) }, { MINIS_CANARY_MAGIC(91), ~MINIS_CANARY_MAGIC(91) },
    { MINIS_CANARY_MAGIC(92), ~MINIS_CANARY_MAGIC(92) }, { MINIS_CANARY_MAGIC(93), ~MINIS_CANARY_MAGIC(93) },
};
static _Atomic int64_t g_canaryFirstBadMs;   // ms after seal, 0 = never seen
static _Atomic uint32_t g_canaryReportedKey;
static _Atomic int64_t g_canaryLastCheckMs = -1000000;

static DiagReg *diag_reg_get(int *mismatch) {
    DiagReg *a = g_diagRegA, *b = g_diagRegB;
    if (mismatch) *mismatch = (a != b);
    DiagReg *r = a ? a : b;
    if (r && r->magic != kDiagRegMagic) {
        r = (b && b != r && b->magic == kDiagRegMagic) ? b : NULL;
    }
    return r;
}

static DiagReg *diag_reg_create(void) {
    size_t size = (sizeof(DiagReg) + (size_t)getpagesize() - 1) & ~((size_t)getpagesize() - 1);
    void *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) return NULL;
    DiagReg *r = (DiagReg *)p;
    memset(r, 0, sizeof(*r));
    r->magic = kDiagRegMagic;
    r->ctxFd = -1;
    return r;
}

void minis_canary_register(volatile MinisCanary *canary, uint64_t magic, const char *name, int arm) {
    if (!canary) return;
    DiagReg *r = diag_reg_get(NULL);
    if (!r) {
        r = diag_reg_create();
        g_diagRegA = r;
        g_diagRegB = r;
    }
    if (!r || r->sealed || r->count >= kCanaryMax) return;
    if (arm) { canary->a = magic; canary->b = ~magic; }
    CanaryEntry *e = &r->e[r->count++];
    e->at = canary;
    e->magic = magic;
    strlcpy(e->name, name ? name : "?", sizeof(e->name));
}

void minis_guard_register(volatile void *page, size_t size, const char *name) {
    if (!page || size == 0) return;
    DiagReg *r = diag_reg_get(NULL);
    if (!r) {
        r = diag_reg_create();
        g_diagRegA = r;
        g_diagRegB = r;
    }
    if (!r || r->sealed || r->nguards >= 4) return;
    r->guards[r->nguards].lo = (uintptr_t)page;
    r->guards[r->nguards].hi = (uintptr_t)page + size;
    strlcpy(r->guards[r->nguards].name, name ? name : "?", sizeof(r->guards[0].name));
    r->nguards++;
}

int minis_guard_hit(const void *addr) {
    const DiagReg *r = diag_reg_get(NULL);
    if (!r || !addr) return 0;
    uintptr_t a = (uintptr_t)addr;
    for (uint32_t i = 0; i < r->nguards && i < 4; i++) {
        if (r->guards[i].armed && a >= r->guards[i].lo && a < r->guards[i].hi) return (int)i + 1;
    }
    return 0;
}

static void diag_add_range(DiagReg *r, const char *name, const void *lo, unsigned long size) {
    if (!lo || size == 0 || r->nranges >= kDiagRanges) return;
    DiagRange *d = &r->ranges[r->nranges++];
    d->lo = (uintptr_t)lo;
    d->hi = (uintptr_t)lo + size;
    strlcpy(d->name, name, sizeof(d->name));
}

/// Once, at install (CrashSignalHandler +install): the section canaries, the
/// main image's ranges and TLV descriptors, the context fd; then the page
/// becomes read-only.
static void diag_core_seal(int ctxFd, int guardsEnabled, const char *build, int guardHitsFd, const char *guardReport) {
    DiagReg *r = diag_reg_get(NULL);
    if (!r) {
        r = diag_reg_create();
        g_diagRegA = r;
        g_diagRegB = r;
    }
    if (!r || r->sealed) return;
    for (int i = 0; i < 4; i++) {
        char name[kCanaryNameLen] = "sect.0";
        name[5] = (char)('0' + i);
        minis_canary_register(&g_sectCanary[i], MINIS_CANARY_MAGIC(90 + i), name, 0);
    }
    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    r->slide = (uintptr_t)_dyld_get_image_vmaddr_slide(0);
    if (mh) {
        unsigned long size = 0;
        const uint8_t *tlv = getsectiondata(mh, "__DATA", "__thread_vars", &size);
        if (tlv && size >= 24) {
            r->tlvStart = (uintptr_t)tlv;
            r->tlvCount = (uint32_t)(size / 24);
            for (uint32_t i = 0; i < r->tlvCount && !r->tlvThunk; i++) r->tlvThunk = ((const uintptr_t *)tlv)[i * 3];
        }
        // Sections first: the classifier takes the first range that holds an address.
        static const char *const sects[] = { "__thread_vars", "__bss", "__common", "__data" };
        for (size_t i = 0; i < sizeof(sects) / sizeof(sects[0]); i++) {
            size = 0;
            const uint8_t *p = getsectiondata(mh, "__DATA", sects[i], &size);
            diag_add_range(r, sects[i], p, size);
        }
        static const char *const segs[] = { "__DATA", "__DATA_CONST", "__TEXT" };
        for (size_t i = 0; i < sizeof(segs) / sizeof(segs[0]); i++) {
            size = 0;
            const uint8_t *p = getsegmentdata(mh, segs[i], &size);
            diag_add_range(r, segs[i], p, size);
        }
    }
    r->ctxFd = ctxFd;
    r->guardHitsFd = guardHitsFd;
    strlcpy(r->build, build ? build : "?", sizeof(r->build));
    strlcpy(r->guardReport, guardReport ? guardReport : "", sizeof(r->guardReport));
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    r->tbNumer = tb.numer ? tb.numer : 1;
    r->tbDenom = tb.denom ? tb.denom : 1;
    r->sealedAt = mach_absolute_time();
    // [FEAT-261107-04] Each guard page read-only, when it is a whole number
    // of pages on a page boundary (it always is in the app: 16 KB aligned).
    if (guardsEnabled) {
        uintptr_t pg = (uintptr_t)getpagesize();
        for (uint32_t i = 0; i < r->nguards && i < 4; i++) {
            uintptr_t lo = r->guards[i].lo, hi = r->guards[i].hi;
            if ((lo & (pg - 1)) || ((hi - lo) & (pg - 1))) continue;
            if (mprotect((void *)lo, hi - lo, PROT_READ) == 0) { r->guards[i].armed = 1; r->guardsArmed++; }
        }
    }
    atomic_store_explicit(&g_diagGauges[MinisDiagGaugeGuardPages], (int64_t)r->guardsArmed, memory_order_relaxed);
    r->sealed = 1;
    size_t page = ((sizeof(DiagReg) + (size_t)getpagesize() - 1) & ~((size_t)getpagesize() - 1));
    mprotect(r, page, PROT_READ);
}

static int64_t diag_ms_since_seal(const DiagReg *r) {
    if (!r || !r->sealedAt) return 0;
    uint64_t dt = mach_absolute_time() - r->sealedAt;
    return (int64_t)(dt * r->tbNumer / r->tbDenom / 1000000ULL);
}

typedef struct {
    uint32_t total, ok, zeroed, changed;
    uint32_t mask;              // bit i: entry i damaged
    const char *pattern;        // none / single / contiguous / scattered
    uint32_t tlvTotal, tlvZero, tlvChanged;
    int tlvFirst, tlvLast;      // indexes of the first / last damaged descriptor, -1 if none
    int tlvSpanAll;             // every descriptor between them damaged too
    int regLost, regMismatch;
} CanaryScan;

/// 0 intact, 1 both words zero, 2 changed some other way.
static int canary_state(const CanaryEntry *e) {
    uint64_t a = e->at->a, b = e->at->b;
    if (a == e->magic && b == ~e->magic) return 0;
    return (a == 0 && b == 0) ? 1 : 2;
}

static void canary_scan(CanaryScan *s) {
    memset(s, 0, sizeof(*s));
    s->pattern = "none";
    s->tlvFirst = s->tlvLast = -1;
    const DiagReg *r = diag_reg_get(&s->regMismatch);
    if (!r) { s->regLost = 1; s->pattern = "unknown"; return; }
    uint32_t n = r->count < kCanaryMax ? r->count : kCanaryMax;
    uintptr_t lo = UINTPTR_MAX, hi = 0;
    for (uint32_t i = 0; i < n; i++) {
        s->total++;
        int st = canary_state(&r->e[i]);
        if (st == 0) { s->ok++; continue; }
        if (st == 1) s->zeroed++; else s->changed++;
        s->mask |= 1u << i;
        uintptr_t a = (uintptr_t)r->e[i].at;
        if (a < lo) lo = a;
        if (a > hi) hi = a;
    }
    uint32_t bad = s->zeroed + s->changed;
    if (bad == 1) s->pattern = "single";
    if (bad > 1) {
        s->pattern = "contiguous";
        for (uint32_t i = 0; i < n; i++) {
            uintptr_t a = (uintptr_t)r->e[i].at;
            if (!(s->mask & (1u << i)) && a > lo && a < hi) { s->pattern = "scattered"; break; }
        }
    }
    const uintptr_t *d = (const uintptr_t *)r->tlvStart;
    s->tlvTotal = d ? r->tlvCount : 0;
    for (uint32_t i = 0; i < s->tlvTotal; i++) {
        uintptr_t thunk = d[i * 3];
        if (thunk == r->tlvThunk) continue;
        if (thunk == 0) s->tlvZero++; else s->tlvChanged++;
        if (s->tlvFirst < 0) s->tlvFirst = (int)i;
        s->tlvLast = (int)i;
    }
    if (s->tlvFirst >= 0) {
        s->tlvSpanAll = 1;
        for (int i = s->tlvFirst; i <= s->tlvLast; i++) {
            if (d[i * 3] == r->tlvThunk) { s->tlvSpanAll = 0; break; }
        }
    }
}

/// "[canary] n=12 ok=12 zeroed=0 changed=0 pattern=none tlv=30 tlv_zero=0
/// tlv_changed=0 reg=ok first_bad_ms=-", then one "[canary] bad ..." line per
/// damaged canary and a "[canary] tlv ..." line when descriptors are damaged.
/// Addresses are image addresses (slide removed) for the main image, so they
/// can be looked up with nm.
static void out_canary(DiagOut *o, const CanaryScan *s) {
    const DiagReg *r = diag_reg_get(NULL);
    out_str(o, "[canary] n=");
    out_dec(o, s->total);
    out_str(o, " ok=");
    out_dec(o, s->ok);
    out_str(o, " zeroed=");
    out_dec(o, s->zeroed);
    out_str(o, " changed=");
    out_dec(o, s->changed);
    out_str(o, " pattern=");
    out_str(o, s->pattern);
    out_str(o, " tlv=");
    out_dec(o, s->tlvTotal);
    out_str(o, " tlv_zero=");
    out_dec(o, s->tlvZero);
    out_str(o, " tlv_changed=");
    out_dec(o, s->tlvChanged);
    out_str(o, s->regLost ? " reg=lost" : (s->regMismatch ? " reg=mismatch" : " reg=ok"));
    int64_t first = atomic_load_explicit(&g_canaryFirstBadMs, memory_order_relaxed);
    out_str(o, " first_bad_ms=");
    if (first > 0) out_dec(o, first); else out_str(o, "-");
    out_str(o, "\n");
    if (!r) return;
    uint32_t n = r->count < kCanaryMax ? r->count : kCanaryMax;
    for (uint32_t i = 0; i < n; i++) {
        if (!(s->mask & (1u << i))) continue;
        const CanaryEntry *e = &r->e[i];
        out_str(o, "[canary] bad name=");
        out_bounded(o, e->name, kCanaryNameLen - 1);
        out_str(o, " addr=");
        out_hex(o, (uintptr_t)e->at - r->slide);
        out_str(o, canary_state(e) == 1 ? " state=zeroed a=" : " state=changed a=");
        out_hex16(o, e->at->a);
        out_str(o, " b=");
        out_hex16(o, e->at->b);
        out_str(o, "\n");
    }
    if (s->tlvFirst >= 0) {
        out_str(o, "[canary] tlv first=");
        out_dec(o, s->tlvFirst);
        out_str(o, " last=");
        out_dec(o, s->tlvLast);
        out_str(o, s->tlvSpanAll ? " span=all" : " span=partial");
        out_str(o, " addr=");
        out_hex(o, r->tlvStart + (uintptr_t)s->tlvFirst * 24 - r->slide);
        out_str(o, "\n");
    }
}

/// From the app (not the handler): returns the length of a report written
/// into `buf`, or 0 when nothing changed since the last one or the check ran
/// less than `minIntervalMs` ago.
static size_t canary_check_text(int64_t minIntervalMs, char *buf, size_t cap) {
    const DiagReg *r = diag_reg_get(NULL);
    int64_t now = diag_ms_since_seal(r);
    if (minIntervalMs > 0) {
        int64_t last = atomic_load_explicit(&g_canaryLastCheckMs, memory_order_relaxed);
        if (now - last < minIntervalMs) return 0;
    }
    atomic_store_explicit(&g_canaryLastCheckMs, now, memory_order_relaxed);
    CanaryScan s;
    canary_scan(&s);
    uint32_t bad = s.zeroed + s.changed + s.tlvZero + s.tlvChanged + (uint32_t)s.regLost;
    if (bad > 0) {
        int64_t expected = 0;
        atomic_compare_exchange_strong(&g_canaryFirstBadMs, &expected, now > 0 ? now : 1);
    }
    uint32_t key = s.mask ^ (s.tlvZero << 24) ^ (s.tlvChanged << 28) ^ ((uint32_t)s.regLost << 31);
    if (atomic_exchange(&g_canaryReportedKey, key) == key) return 0;
    DiagOut o = { -1, buf, cap, 0 };
    if (buf && cap) buf[0] = '\0';
    out_canary(&o, &s);
    return o.len;
}

// -- Registers, thread, regions (handler only)

static void out_regs(DiagOut *o, void *ucontext) {
    ucontext_t *uc = (ucontext_t *)ucontext;
    if (!uc || !uc->uc_mcontext) { out_str(o, "[regs] none\n"); return; }
#if defined(__arm64__)
    out_str(o, "[regs]");
    for (int i = 0; i < 29; i++) {
        char name[6] = { ' ', 'x', 0, 0, 0, 0 };
        if (i < 10) { name[2] = (char)('0' + i); name[3] = '='; }
        else { name[2] = (char)('0' + i / 10); name[3] = (char)('0' + i % 10); name[4] = '='; }
        out_str(o, name);
        out_hex(o, (uintptr_t)uc->uc_mcontext->__ss.__x[i]);
    }
    out_str(o, " fp=");
    out_hex(o, (uintptr_t)__darwin_arm_thread_state64_get_fp(uc->uc_mcontext->__ss));
    out_str(o, " lr=");
    out_hex(o, (uintptr_t)__darwin_arm_thread_state64_get_lr(uc->uc_mcontext->__ss));
    out_str(o, " sp=");
    out_hex(o, (uintptr_t)__darwin_arm_thread_state64_get_sp(uc->uc_mcontext->__ss));
    out_str(o, " pc=");
    out_hex(o, (uintptr_t)__darwin_arm_thread_state64_get_pc(uc->uc_mcontext->__ss));
    out_str(o, " cpsr=");
    out_hex(o, (uintptr_t)uc->uc_mcontext->__ss.__cpsr);
    out_str(o, " far=");
    out_hex(o, (uintptr_t)uc->uc_mcontext->__es.__far);
    out_str(o, " esr=");
    out_hex(o, (uintptr_t)uc->uc_mcontext->__es.__esr);
    out_str(o, "\n");
#elif defined(__x86_64__)
    const _STRUCT_X86_THREAD_STATE64 *t = &uc->uc_mcontext->__ss;
    out_str(o, "[regs] rip="); out_hex(o, (uintptr_t)t->__rip);
    out_str(o, " rsp="); out_hex(o, (uintptr_t)t->__rsp);
    out_str(o, " rbp="); out_hex(o, (uintptr_t)t->__rbp);
    out_str(o, " rax="); out_hex(o, (uintptr_t)t->__rax);
    out_str(o, " rbx="); out_hex(o, (uintptr_t)t->__rbx);
    out_str(o, " rcx="); out_hex(o, (uintptr_t)t->__rcx);
    out_str(o, " rdx="); out_hex(o, (uintptr_t)t->__rdx);
    out_str(o, " rdi="); out_hex(o, (uintptr_t)t->__rdi);
    out_str(o, " rsi="); out_hex(o, (uintptr_t)t->__rsi);
    out_str(o, " fault="); out_hex(o, (uintptr_t)uc->uc_mcontext->__es.__faultvaddr);
    out_str(o, "\n");
#else
    out_str(o, "[regs] unsupported\n");
#endif
}

/// [INV-261109-03] The memory around the fault address and around every
/// register that holds a plausible heap / stack address: 96 bytes from 16
/// before it, as 8-byte little-endian words. A freed object reused by
/// another allocation shows its new owner here (a pthread mutex starts with
/// "MUTX" 0x4d555458; iSH's lock_t has its owner pthread_t 64 bytes in).
/// vm_read_overwrite returns an error for unmapped memory instead of
/// faulting, so this cannot crash the handler. At most 10 lines.
/// "[mem] far=0x... from=0x...: 0000000000000000 000000004d555458 ..." or "... unreadable"
static void out_mem_one(DiagOut *o, const char *name, uintptr_t addr) {
    uintptr_t start = (addr & ~(uintptr_t)7) - 16;
    uint64_t words[12];
    vm_size_t got = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)start, sizeof(words),
                                         (vm_address_t)words, &got);
    out_str(o, "[mem] ");
    out_str(o, name);
    out_str(o, "=");
    out_hex(o, addr);
    if (kr != KERN_SUCCESS || got != sizeof(words)) { out_str(o, " unreadable\n"); return; }
    out_str(o, " from=");
    out_hex(o, start);
    out_str(o, ":");
    for (int i = 0; i < 12; i++) { out_str(o, " "); out_hex16(o, words[i]); }
    out_str(o, "\n");
}

static void out_mem(DiagOut *o, void *ucontext) {
#if defined(__arm64__)
    ucontext_t *uc = (ucontext_t *)ucontext;
    if (!uc || !uc->uc_mcontext) return;
    out_mem_one(o, "far", (uintptr_t)uc->uc_mcontext->__es.__far);
    uintptr_t seen[10];
    int n = 0;
    seen[n++] = (uintptr_t)uc->uc_mcontext->__es.__far & ~(uintptr_t)7;
    // Argument and callee-saved registers first: the object being released
    // usually sits in one of them.
    static const int order[] = { 0, 1, 2, 3, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 4, 5, 6, 7 };
    for (size_t i = 0; i < sizeof(order) / sizeof(order[0]) && n < 10; i++) {
        uintptr_t v = (uintptr_t)uc->uc_mcontext->__ss.__x[order[i]];
        // A user-space pointer: above the 4 GB zero page, below the top of
        // the address space, not a small integer or a tagged / signed value.
        if (v < 0x100000000ull || v >= 0x0000800000000000ull) continue;
        int dup = 0;
        for (int j = 0; j < n; j++) if (seen[j] == (v & ~(uintptr_t)7)) dup = 1;
        if (dup) continue;
        seen[n++] = v & ~(uintptr_t)7;
        char name[5] = { 'x', 0, 0, 0, 0 };
        int r = order[i];
        if (r < 10) name[1] = (char)('0' + r);
        else { name[1] = (char)('0' + r / 10); name[2] = (char)('0' + r % 10); }
        out_mem_one(o, name, v);
    }
#else
    (void)o; (void)ucontext;
#endif
}

/// [INV-261110-02] The OUTERMOST frames of the faulting thread. A system crash
/// report keeps only the innermost 511 frames, so for a stack overflow (the
/// iOS 16 PropertyList release recursion: thousands of identical frames) the
/// code that started it is always cut off. Walk the frame-pointer chain to
/// its end instead, within the thread's own stack bounds and strictly upward
/// (anything else ends the walk), keep the last 24 return addresses, and
/// print them as image+offset. Reads only memory inside the stack mapping.
/// "[fpwalk] frames=40211 outermost=24: Minis +0x1a2b ... | SwiftUI +0x..."
static void out_fpwalk(DiagOut *o, void *ucontext) {
#if defined(__arm64__)
    ucontext_t *uc = (ucontext_t *)ucontext;
    if (!uc || !uc->uc_mcontext) return;
    pthread_t self = pthread_self();
    uintptr_t hi = (uintptr_t)pthread_get_stackaddr_np(self);
    uintptr_t lo = hi - (uintptr_t)pthread_get_stacksize_np(self);
    uintptr_t fp = (uintptr_t)__darwin_arm_thread_state64_get_fp(uc->uc_mcontext->__ss);
    enum { kKeep = 24 };
    uintptr_t ring[kKeep];
    unsigned long frames = 0;
    while (fp >= lo && fp + 16 <= hi && (fp & 7) == 0) {
        uintptr_t next = ((uintptr_t *)fp)[0];
        uintptr_t lr = ((uintptr_t *)fp)[1];
#if __has_feature(ptrauth_calls)
        lr &= 0x0000000FFFFFFFFFull;
#endif
        ring[frames % kKeep] = lr;
        frames++;
        if (next <= fp) break;
        fp = next;
    }
    out_str(o, "[fpwalk] frames=");
    out_dec(o, (long long)frames);
    unsigned long kept = frames < kKeep ? frames : kKeep;
    out_str(o, " outermost=");
    out_dec(o, (long long)kept);
    out_str(o, ":");
    for (unsigned long i = frames - kept; i < frames; i++) {
        uintptr_t pc = ring[i % kKeep];
        Dl_info info;
        out_str(o, " ");
        if (pc && dladdr((void *)pc, &info) && info.dli_fname && info.dli_fbase) {
            const char *slash = strrchr(info.dli_fname, '/');
            out_str(o, slash ? slash + 1 : info.dli_fname);
            out_str(o, " +");
            out_hex(o, pc - (uintptr_t)info.dli_fbase);
        } else {
            out_hex(o, pc);
        }
        if (i + 1 < frames) out_str(o, " |");
    }
    out_str(o, "\n");
#else
    (void)o; (void)ucontext;
#endif
}

/// [INV-261110-02] In the PropertyList release recursion x20 is the node
/// being released (SwiftUI PropertyList.Element: +0x10 keyType, +0x18
/// before, +0x20 after, +0x28 length of the list it heads). Print its key
/// type (metadata address and nearest symbol) and length. Read with
/// vm_read_overwrite: for any other crash x20 is just a register and this
/// prints "unreadable" or noise.
static void out_x20node(DiagOut *o, void *ucontext) {
#if defined(__arm64__)
    ucontext_t *uc = (ucontext_t *)ucontext;
    if (!uc || !uc->uc_mcontext) return;
    uintptr_t x20 = (uintptr_t)uc->uc_mcontext->__ss.__x[20];
    out_str(o, "[x20node] addr=");
    out_hex(o, x20);
    uint64_t w[8];
    vm_size_t got = 0;
    if (x20 < 0x100000000ull || vm_read_overwrite(mach_task_self(), (vm_address_t)x20, sizeof(w), (vm_address_t)w, &got) != KERN_SUCCESS
        || got != sizeof(w)) {
        out_str(o, " unreadable\n");
        return;
    }
    out_str(o, " keyType=");
    out_hex(o, (uintptr_t)w[2]);
    Dl_info info;
    if (w[2] && dladdr((void *)(uintptr_t)w[2], &info) && info.dli_sname) {
        out_str(o, " (");
        out_bounded(o, info.dli_sname, 120);
        out_str(o, ")");
    }
    out_str(o, " length=");
    out_dec(o, (long long)w[5]);
    out_str(o, " before=");
    out_hex(o, (uintptr_t)w[3]);
    out_str(o, " after=");
    out_hex(o, (uintptr_t)w[4]);
    out_str(o, "\n");
#else
    (void)o; (void)ucontext;
#endif
}

/// "[thread] tid=1234 name=com.apple.network.connections queue=... stack=0x..-0x.. altstack=1"
static void out_thread(DiagOut *o) {
    uint64_t tid = 0;
    pthread_threadid_np(NULL, &tid);
    out_str(o, "[thread] tid=");
    out_dec(o, (long long)tid);
    char name[64] = {0};
    pthread_getname_np(pthread_self(), name, sizeof(name));
    out_str(o, " name=");
    out_bounded(o, name, sizeof(name) - 1);
    out_str(o, " queue=");
    out_bounded(o, dispatch_queue_get_label(DISPATCH_CURRENT_QUEUE_LABEL), 63);
    uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(pthread_self());
    size_t size = pthread_get_stacksize_np(pthread_self());
    out_str(o, " stack=");
    out_hex(o, top - size);
    out_str(o, "-");
    out_hex(o, top);
    stack_t ss;
    out_str(o, (sigaltstack(NULL, &ss) == 0 && (ss.ss_flags & SS_ONSTACK)) ? " altstack=1\n" : " altstack=0\n");
}

/// " <label>=<kind>": null, a main-image section or segment (with its image
/// address), stack(self), heap(tag=N), stack(other), image:<file>,
/// mapped(tag=N,prot=rwx) or unmapped.
static void out_region(DiagOut *o, const char *label, uintptr_t a) {
    out_str(o, " ");
    out_str(o, label);
    out_str(o, "=");
    if (a == 0) { out_str(o, "null"); return; }
    const DiagReg *r = diag_reg_get(NULL);
    if (r) {
        for (uint32_t i = 0; i < r->nranges && i < kDiagRanges; i++) {
            if (a >= r->ranges[i].lo && a < r->ranges[i].hi) {
                out_str(o, r->ranges[i].name);
                out_str(o, "@");
                out_hex(o, a - r->slide);
                return;
            }
        }
    }
    uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(pthread_self());
    size_t ssize = pthread_get_stacksize_np(pthread_self());
    if (a < top && a >= top - ssize) { out_str(o, "stack(self)"); return; }
    vm_address_t addr = (vm_address_t)a;
    vm_size_t size = 0;
    natural_t depth = 64;
    vm_region_submap_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
    kern_return_t kr = vm_region_recurse_64(mach_task_self(), &addr, &size, &depth,
                                            (vm_region_recurse_info_t)&info, &count);
    if (kr != KERN_SUCCESS || (uintptr_t)addr > a) { out_str(o, "unmapped"); return; }
    unsigned tag = info.user_tag;
    if (tag >= 1 && tag <= 11) { out_str(o, "heap(tag="); out_dec(o, tag); out_str(o, ")"); return; }
    if (tag == 30) { out_str(o, "stack(other)"); return; }
    Dl_info dl;
    if (dladdr((const void *)a, &dl) != 0 && dl.dli_fname) {
        const char *slash = strrchr(dl.dli_fname, '/');
        out_str(o, "image:");
        out_bounded(o, slash ? slash + 1 : dl.dli_fname, 48);
        return;
    }
    char prot[4] = { (info.protection & VM_PROT_READ) ? 'r' : '-', (info.protection & VM_PROT_WRITE) ? 'w' : '-',
                     (info.protection & VM_PROT_EXECUTE) ? 'x' : '-', 0 };
    out_str(o, "mapped(tag=");
    out_dec(o, tag);
    out_str(o, ",prot=");
    out_str(o, prot);
    out_str(o, ")");
}

static void out_regions(DiagOut *o, siginfo_t *info, void *ucontext) {
    out_str(o, "[region]");
    out_region(o, "si_addr", info ? (uintptr_t)info->si_addr : 0);
    ucontext_t *uc = (ucontext_t *)ucontext;
#if defined(__arm64__)
    if (uc && uc->uc_mcontext) {
        out_region(o, "far", (uintptr_t)uc->uc_mcontext->__es.__far);
        out_region(o, "pc", (uintptr_t)__darwin_arm_thread_state64_get_pc(uc->uc_mcontext->__ss));
        out_region(o, "lr", (uintptr_t)__darwin_arm_thread_state64_get_lr(uc->uc_mcontext->__ss));
        out_region(o, "x0", (uintptr_t)uc->uc_mcontext->__ss.__x[0]);
        out_region(o, "x8", (uintptr_t)uc->uc_mcontext->__ss.__x[8]);
    }
#elif defined(__x86_64__)
    if (uc && uc->uc_mcontext) out_region(o, "rip", (uintptr_t)uc->uc_mcontext->__ss.__rip);
#endif
    out_str(o, "\n");
}

int minis_tlv_state(void) {
    const DiagReg *r = diag_reg_get(NULL);
    if (!r || !r->sealed) return -1;
    const uintptr_t *d = (const uintptr_t *)r->tlvStart;
    if (!d || !r->tlvThunk) return 1;
    for (uint32_t i = 0; i < r->tlvCount; i++) {
        if (d[i * 3] != r->tlvThunk) return 0;
    }
    return 1;
}

/// "[guard] hit name=sect addr=<image addr> off=0x10 (the write was stopped
/// there; the writer is the faulting thread)", or nothing.
static void out_guard_hit(DiagOut *o, siginfo_t *info, void *ucontext) {
    uintptr_t a = info ? (uintptr_t)info->si_addr : 0;
    int g = minis_guard_hit((const void *)a);
#if defined(__arm64__)
    ucontext_t *uc = (ucontext_t *)ucontext;
    if (!g && uc && uc->uc_mcontext) {
        a = (uintptr_t)uc->uc_mcontext->__es.__far;
        g = minis_guard_hit((const void *)a);
    }
#else
    (void)ucontext;
#endif
    if (!g) return;
    const DiagReg *r = diag_reg_get(NULL);
    out_str(o, "[guard] hit name=");
    out_bounded(o, r->guards[g - 1].name, 15);
    out_str(o, " addr=");
    out_hex(o, a - r->slide);
    out_str(o, " off=");
    out_hex(o, a - r->guards[g - 1].lo);
    out_str(o, " (a write into a read-only guard page: the faulting thread is the writer)\n");
}

/// "[fault-bt] #i 0x<addr> <image> +0x<off> <symbol>": the faulting thread's
/// own frames from the signal context - pc, lr, then the frame-pointer
/// chain, at most 32, each frame pointer checked to lie on this thread's
/// stack, aligned and rising. For a guard page hit this is the writer.
static void out_frame(DiagOut *o, int i, uintptr_t pc) {
    out_str(o, "[fault-bt] #");
    out_dec(o, i);
    out_str(o, " ");
    out_hex(o, pc);
    Dl_info dl;
    if (pc && dladdr((const void *)pc, &dl) != 0 && dl.dli_fname) {
        const char *slash = strrchr(dl.dli_fname, '/');
        out_str(o, " ");
        out_bounded(o, slash ? slash + 1 : dl.dli_fname, 48);
        out_str(o, " +");
        out_hex(o, pc - (uintptr_t)dl.dli_fbase);
        if (dl.dli_sname) { out_str(o, " "); out_bounded(o, dl.dli_sname, 96); }
    }
    out_str(o, "\n");
}
static uintptr_t strip_pac(uintptr_t p) {
#if __has_feature(ptrauth_calls)
    return (uintptr_t)__builtin_ptrauth_strip((void *)p, 0);
#else
    return p;
#endif
}
/// The faulting thread's frames (pc, lr, frame-pointer chain), at most `max`.
static int collect_fault_frames(void *ucontext, uintptr_t *out, int max) {
    ucontext_t *uc = (ucontext_t *)ucontext;
    if (!uc || !uc->uc_mcontext || max <= 0) return 0;
    int n = 0;
#if defined(__arm64__)
    out[n++] = strip_pac((uintptr_t)__darwin_arm_thread_state64_get_pc(uc->uc_mcontext->__ss));
    if (n < max) out[n++] = strip_pac((uintptr_t)__darwin_arm_thread_state64_get_lr(uc->uc_mcontext->__ss));
    uintptr_t fp = (uintptr_t)__darwin_arm_thread_state64_get_fp(uc->uc_mcontext->__ss);
#elif defined(__x86_64__)
    out[n++] = (uintptr_t)uc->uc_mcontext->__ss.__rip;
    uintptr_t fp = (uintptr_t)uc->uc_mcontext->__ss.__rbp;
#else
    return 0;
#endif
    uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(pthread_self());
    uintptr_t bottom = top - pthread_get_stacksize_np(pthread_self());
    while (n < max) {
        if (fp < bottom || fp + 16 > top || (fp & 7)) break;
        uintptr_t next = ((const uintptr_t *)fp)[0];
        uintptr_t ret = strip_pac(((const uintptr_t *)fp)[1]);
        if (!ret) break;
        out[n++] = ret;
        if (next <= fp) break;
        fp = next;
    }
    return n;
}

/// [FEAT-261107-07] A guard page hit: add it to the hit file (pread, update,
/// pwrite, fsync - no allocation). Only guard hits are counted.
static void guard_note_hit(siginfo_t *info, void *ucontext) {
    const DiagReg *r = diag_reg_get(NULL);
    if (!r || r->guardHitsFd < 0) return;
    uintptr_t a = info ? (uintptr_t)info->si_addr : 0;
    int g = minis_guard_hit((const void *)a);
#if defined(__arm64__)
    ucontext_t *uc = (ucontext_t *)ucontext;
    if (!g && uc && uc->uc_mcontext) { a = (uintptr_t)uc->uc_mcontext->__es.__far; g = minis_guard_hit((const void *)a); }
#endif
    if (!g) return;
    GuardHitFile f;
    if (!guard_hits_read(r->guardHitsFd, &f) || strncmp(f.build, r->build, kGuardBuildLen) != 0) {
        memset(&f, 0, sizeof(f));
        f.magic = kGuardHitMagic;
        f.version = 2;
        strlcpy(f.build, r->build, sizeof(f.build));
    }
    for (int i = kGuardHitSlots - 1; i > 0; i--) { f.timeSec[i] = f.timeSec[i - 1]; f.sinceLaunchMs[i] = f.sinceLaunchMs[i - 1]; }
    f.timeSec[0] = (int64_t)time(NULL);
    f.sinceLaunchMs[0] = diag_ms_since_seal(r);
    f.total++;
    strlcpy(f.lastName, r->guards[g - 1].name, sizeof(f.lastName));
    f.lastOff = a - r->guards[g - 1].lo;
    uintptr_t frames[kGuardFrames];
    int n = collect_fault_frames(ucontext, frames, kGuardFrames);
    f.nFrames = (uint32_t)n;
    for (int i = 0; i < n; i++) f.lastFrames[i] = frames[i] - r->slide;
    pwrite(r->guardHitsFd, &f, sizeof(f), 0);
    fsync(r->guardHitsFd);
}

/// "[guard-state] mode=on|manual_off|auto_off <reason ...>", every crash.
static void out_guard_state(DiagOut *o) {
    const DiagReg *r = diag_reg_get(NULL);
    int64_t mode = atomic_load_explicit(&g_diagGauges[MinisDiagGaugeGuardMode], memory_order_relaxed);
    out_str(o, "[guard-state] mode=");
    out_str(o, mode == 2 ? "auto_off" : (mode == 1 ? "manual_off" : "on"));
    if (r && r->guardReport[0]) { out_str(o, " "); out_bounded(o, r->guardReport, sizeof(r->guardReport) - 1); }
    out_str(o, "\n");
}

static void out_fault_bt(DiagOut *o, void *ucontext) {
    ucontext_t *uc = (ucontext_t *)ucontext;
    if (!uc || !uc->uc_mcontext) return;
#if defined(__arm64__)
    uintptr_t pc = strip_pac((uintptr_t)__darwin_arm_thread_state64_get_pc(uc->uc_mcontext->__ss));
    uintptr_t lr = strip_pac((uintptr_t)__darwin_arm_thread_state64_get_lr(uc->uc_mcontext->__ss));
    uintptr_t fp = (uintptr_t)__darwin_arm_thread_state64_get_fp(uc->uc_mcontext->__ss);
    out_frame(o, 0, pc);
    out_frame(o, 1, lr);
    int i = 2;
#elif defined(__x86_64__)
    uintptr_t fp = (uintptr_t)uc->uc_mcontext->__ss.__rbp;
    out_frame(o, 0, (uintptr_t)uc->uc_mcontext->__ss.__rip);
    int i = 1;
#else
    return;
#endif
    uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(pthread_self());
    uintptr_t bottom = top - pthread_get_stacksize_np(pthread_self());
    for (; i < 32; i++) {
        if (fp < bottom || fp + 16 > top || (fp & 7)) break;
        uintptr_t next = ((const uintptr_t *)fp)[0];
        uintptr_t ret = strip_pac(((const uintptr_t *)fp)[1]);
        if (!ret) break;
        out_frame(o, i, ret);
        if (next <= fp) break;
        fp = next;
    }
}

/// The handler's part, before the iSH probes: memory reads only.
/// [FEAT-261107-06] (INV-261107-05) "[net-timing] path_ago_ms=5 path_f60=21
/// gate_run_ago_ms=5 teardown_ago_ms=812": how long before the crash the
/// network path last changed, the cancel gate last ran and the last teardown
/// line was written ("-" = never in this run). Memory reads and gettimeofday.
static void out_net_timing(DiagOut *o) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    int64_t now = (int64_t)tv.tv_sec * 1000 + tv.tv_usec / 1000;
    static const struct { const char *name; MinisDiagGauge gauge; } ago[] = {
        { " path_ago_ms=", MinisDiagGaugePathChangeMs },
        { " gate_run_ago_ms=", MinisDiagGaugeGateRunMs },
        { " teardown_ago_ms=", MinisDiagGaugeTeardownMs },
    };
    out_str(o, "[net-timing]");
    for (size_t i = 0; i < sizeof(ago) / sizeof(ago[0]); i++) {
        int64_t at = atomic_load_explicit(&g_diagGauges[ago[i].gauge], memory_order_relaxed);
        out_str(o, ago[i].name);
        if (at <= 0) out_str(o, "-");
        else out_dec(o, (long long)(now - at));
        if (ago[i].gauge == MinisDiagGaugePathChangeMs) {
            out_str(o, " path_f60=");
            out_dec(o, (long long)atomic_load_explicit(&g_diagGauges[MinisDiagGaugePathFlips60], memory_order_relaxed));
        }
    }
    out_str(o, "\n");
}

static void write_diag_early(int fd, siginfo_t *info, void *ucontext) {
    if (fd < 0) return;
    DiagOut o = { fd, NULL, 0, 0 };
    out_guard_hit(&o, info, ucontext);
    out_guard_state(&o);
    out_gauges(&o);
    CanaryScan s;
    canary_scan(&s);
    out_canary(&o, &s);
    out_net_env(&o);
    out_net_timing(&o);
    out_regs(&o, ucontext);
    out_mem(&o, ucontext);   // [INV-261109-03]
}

/// The handler's part after the iSH probes: the calls that read other
/// structures (pthread, dispatch, the VM map) come last, so a fault in them
/// costs nothing that was already written.
static void write_diag_late(int fd, siginfo_t *info, void *ucontext) {
    if (fd < 0) return;
    DiagOut o = { fd, NULL, 0, 0 };
    out_net_events(&o);
    out_thread(&o);
    out_x20node(&o, ucontext);   // [INV-261110-02]
    out_fpwalk(&o, ucontext);    // [INV-261110-02]
    out_regions(&o, info, ucontext);
    out_fault_bt(&o, ucontext);
}
// END DiagCore

/// [FEAT-261107-03] The context fd, or its copy on the sealed registry page
/// when the static one was wiped (a wipe of __bss would turn it into 0, and
/// the record would go to stdin).
static int g_ctxFdRestored;
static int ctx_fd(void) {
    int fd = g_contextFd;
    if (fd > STDERR_FILENO) return fd;
    const DiagReg *r = diag_reg_get(NULL);
    if (r && r->ctxFd > STDERR_FILENO) { g_ctxFdRestored = 1; return r->ctxFd; }
    return -1;
}

NSString *_Nullable minis_canary_check_report(int64_t minIntervalMs) {
    char buf[2048];
    size_t n = canary_check_text(minIntervalMs, buf, sizeof(buf));
    if (n == 0) return nil;
    return [[NSString alloc] initWithBytes:buf length:n encoding:NSUTF8StringEncoding];
}

NSString *minis_canary_describe(void) {
    char buf[2048];
    DiagOut o = { -1, buf, sizeof(buf), 0 };
    buf[0] = '\0';
    CanaryScan s;
    canary_scan(&s);
    out_canary(&o, &s);
    return [[NSString alloc] initWithBytes:buf length:o.len encoding:NSUTF8StringEncoding] ?: @"";
}

MINIS_DIAG_CANARIES(crashsig, 1, 2)

// [FEAT-261107-04] One guard page in a section of its own, placed by the
// linker next to __mcanary (below Go's __noptrdata, i.e. below the TLV
// descriptors). The others are in ISHKernel.m (__data and __bss).
MINIS_DIAG_GUARD_PAGE(sect, "__DATA,__mguard")
static NSInteger g_guardPagesArmed;
/// [INV-261110-02] diag_thread_altstack_install's result for the main thread (-1: not run).
static NSInteger g_mainAltstack = -1;
static NSInteger g_guardMode;
static NSString *g_guardAutoReport;
static char g_guardHitsPath[1024];

/// [FEAT-261027-15] After the context line: the crashing thread's iSH
/// ownership (running kernel code now, or a worker iSH renamed earlier), the
/// iSH counters and the last 64 kernel events. Async-signal-safe (static
/// buffer, write() only); the next launch puts it in the crash report with the
/// context.
static void write_ish_diag(int fd, int tlvDamaged) {
#if MINIS_ISH_DIAG
    // [FIX-261107-06] iSH's probe reads its thread-locals (`current`, the
    // thread marker). With a zeroed TLV thunk that read jumps to PC 0 inside
    // this handler, where the signal is blocked, and the kernel ends the app
    // with "PC 0" instead of the real fault. Skip it then.
    if (fd >= 0 && !tlvDamaged) ish_diag_write_crash(fd);
#else
    (void)tlvDamaged;
#endif
    write_netpool(fd);
    write_netpool_fails(fd);
}

/// [FEAT-261107-03] Everything one crash writes after the context line, in
/// order of how little it can fault: memory reads (gauges, canaries, the
/// network environment, registers), the iSH probes and LLM pool, then the
/// calls that read other structures (net events, thread, regions).
static void write_crash_record(int sig, siginfo_t *info, void *ucontext, const char *via) {
    write_context(sig, info, ucontext, via);
    guard_note_hit(info, ucontext);   // [FEAT-261107-07] first, while nothing else can fault
    int fd = ctx_fd();
    if (fd >= 0 && g_ctxFdRestored) write_str(fd, "[diag] ctx_fd=restored (the static copy read <= 2)\n");
    write_diag_early(fd, info, ucontext);
    int tlvDamaged = minis_tlv_state() == 0;
    if (fd >= 0 && tlvDamaged) write_str(fd, "[diag] tlv_damaged=1: iSH probes skipped (they read thread-locals)\n");
    write_ish_diag(fd, tlvDamaged);
    write_diag_late(fd, info, ucontext);
    capture_and_write_stack(sig);
}

#pragma mark - Signal handler

static void crash_signal_handler(int sig, siginfo_t *info, void *ucontext) {
    // Re-entrancy guard — only prevents recursive signal-in-signal (a crash
    // inside this handler). Skip the work and end the same way.
    if (__sync_val_compare_and_swap(&g_handlingSignal, 0, 1) != 0) {
        minis_signal_finish(sig, info, ucontext);
        return;
    }

    write_crash_record(sig, info, ucontext, "app");

    // [T-crash-signal-refault] Restore SIG_DFL, then RETURN for a synchronous
    // fault so the instruction re-faults and the system records the REAL
    // exception (EXC_BAD_ACCESS with its address, EXC_BREAKPOINT, ...), and
    // re-raise only a sent signal (abort(), kill). The old unconditional
    // re-raise turned every fault into `EXC_CRASH` with codes 0 / far 0.
    // ReportCrash and MetricKit still see the crash either way.
    minis_signal_finish(sig, info, ucontext);
}

/// [T-crash-signal-refault] Entry point for a handler installed on top of this
/// one (iSH's JIT recovery handler) to hand over a signal from a thread it does
/// not own. Records the same context, marked with the caller; does NOT end the
/// signal - the caller does, with minis_signal_finish().
void minis_crash_signal_record(int sig, siginfo_t *info, void *ucontext, const char *via) {
    if (__sync_val_compare_and_swap(&g_handlingSignal, 0, 1) != 0) return;
    write_crash_record(sig, info, ucontext, via);
}

#pragma mark - iSH diagnostic probes  [FEAT-261027-15]

NSString *_Nullable minis_ish_diag_counters(void) {
#if MINIS_ISH_DIAG
    char text[2048];
    size_t n = ish_diag_describe(text, sizeof(text));
    return [[NSString alloc] initWithBytes:text length:n encoding:NSUTF8StringEncoding];
#else
    return nil;
#endif
}

void minis_ish_diag_borrow_begin(void) {
#if MINIS_ISH_DIAG
    ish_diag_borrow_begin();
#endif
}

void minis_ish_diag_borrow_end(void) {
#if MINIS_ISH_DIAG
    ish_diag_borrow_end();
#endif
}

#pragma mark - NSException handler

static NSUncaughtExceptionHandler *g_prevExceptionHandler = nil;

/// Log `exception` and write it to the crash-stack file. `via` names the path
/// that delivered it. Shared by the uncaught-exception handler and the AppKit
/// hook below.
static void record_exception(NSException *exception, NSString *via) {
    // [T-ios-mac-uncaught-nsexception] Emit the name/reason through NSLog FIRST,
    // before touching the filesystem.
    //
    // Two reasons this is not redundant with the crash file below. (1) NSLog is
    // what LoggingManager captures into the daily log, so the reason survives in
    // a log the user can export immediately — the crash file is only surfaced on
    // the NEXT launch, and only if one happens. (2) On macOS the App Store crash
    // report strips `Application Specific Information`, which is exactly where
    // the NSException reason would otherwise appear: the report for OpenMinis'
    // Mac crashes showed only `_crashOnException:` with no reason at all. This
    // line is the one that makes the next occurrence diagnosable.
    //
    // userInfo is included because NSInvalidArgumentException from KVC carries
    // the offending key there, which usually names the culprit outright.
    NSLog(@"🛑 [UncaughtException] (%@) %@ — %@ | userInfo=%@ | callStack=%@",
          via,
          exception.name,
          exception.reason ?: @"(no reason)",
          exception.userInfo ?: @{},
          exception.callStackSymbols ?: @[]);

    if (g_crashStackPath[0] != '\0') {
        int fd = open(g_crashStackPath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd >= 0) {
            // Exception info (using ObjC here is acceptable — we're not in
            // a signal handler, just an exception handler on the throwing thread)
            NSString *header = [NSString stringWithFormat:@"NSException (%@): %@ — %@\n",
                                via, exception.name, exception.reason ?: @"(no reason)"];
            write_str(fd, header.UTF8String);

            NSArray<NSNumber *> *addrs = exception.callStackReturnAddresses;
            char numBuf[24];
            for (NSUInteger i = 0; i < addrs.count && i < 64; i++) {
                uintptr_t addr = addrs[i].unsignedLongValue;
                char *idx = itoa_safe(i, numBuf, sizeof(numBuf));
                write_str(fd, "  #");
                write_str(fd, idx);
                write_str(fd, " ");

                Dl_info info;
                if (dladdr((const void *)addr, &info) != 0) {
                    const char *img = "?";
                    if (info.dli_fname) {
                        const char *slash = strrchr(info.dli_fname, '/');
                        img = slash ? slash + 1 : info.dli_fname;
                    }
                    write_str(fd, img);
                    write_str(fd, " +");
                    if (info.dli_fbase) {
                        uintptr_t off = addr - (uintptr_t)info.dli_fbase;
                        char *hex = htoa_safe(off, numBuf, sizeof(numBuf));
                        write_str(fd, hex);
                    }
                    if (info.dli_sname) {
                        write_str(fd, " ");
                        write_str(fd, info.dli_sname);
                    }
                }
                write_str(fd, "\n");
            }
            close(fd);
        }
    }
}

/// The exception the AppKit crash hook below rethrew. It comes back here as
/// uncaught; it was already recorded, so only the previous handler runs.
static __unsafe_unretained NSException *g_rethrownByAppKitHook = nil;

static void uncaught_exception_handler(NSException *exception) {
    if (exception != nil && exception == g_rethrownByAppKitHook) {
        if (g_prevExceptionHandler) g_prevExceptionHandler(exception);
        return;
    }
    if (__sync_val_compare_and_swap(&g_handlingException, 0, 1) != 0) return;
    record_exception(exception, @"uncaught");
    if (g_prevExceptionHandler) {
        g_prevExceptionHandler(exception);
    }
}

#pragma mark - AppKit (iPad app on Mac)

/// [T-mac-appkit-exception-capture] On a Mac, an exception thrown while
/// AppKit dispatches an event, a timer or a notification is caught by
/// -[NSApplication run], handed to -reportException:, and the process traps in
/// +[NSApplication _crashOnException:]. The uncaught-exception handler above
/// is never called on that path, and the App Store crash report keeps neither
/// the reason nor the throw stack: the TestFlight crash group
/// (1.13(4) to 1.16(3), all macOS, EXC_BREAKPOINT at _crashOnException:) shows
/// nothing else. Verified with a plain AppKit program on macOS 27: a timer
/// that throws exits with SIGTRAP and prints nothing; with this hook the
/// exception, reason and the throw-site stack are available.
static IMP g_origReportException = NULL;

static void minis_reportException(id self, SEL _cmd, NSException *exception) {
    if (exception != nil && exception == g_rethrownByAppKitHook) {
        // Second pass, from the uncaught handler: already recorded.
    } else if (__sync_val_compare_and_swap(&g_handlingException, 0, 1) == 0) {
        record_exception(exception, @"-[NSApplication reportException:]");
        // Only reached again if AppKit decides not to crash; a later exception
        // must still be recorded.
        g_handlingException = 0;
    }
    ((void (*)(id, SEL, NSException *))g_origReportException)(self, _cmd, exception);
}

/// [INV-261106-02] Recording alone was not enough: the record stays on the
/// user's Mac (CrashReporter shows it in-app, nothing uploads it), and every
/// report in the group since 1.16(4) still shows only the hook frame above.
///
/// +[NSApplication _crashOnException:] is only reached once AppKit has decided
/// to crash. Every report in the group reaches it, so for this iPad app on a
/// Mac it is fatal; a Mac Catalyst or plain AppKit app only logs unless
/// NSApplicationCrashOnExceptions is on. At that point the hook rethrows the
/// exception once instead. It leaves -[NSApplication run] uncaught, goes
/// through objc_terminate and the uncaught handlers, and AppKit traps on the
/// second pass - but the crash report now carries the exception type, reason
/// and "Last Exception Backtrace" with the original throw site, which the App
/// Store report keeps. Checked on macOS 27.0.1 with a Mac Catalyst probe that
/// throws from a timer: without the hook the report has no exception backtrace,
/// with it the backtrace starts at the throwing function. An exception AppKit
/// would only log never gets here, so that path is unchanged.
static IMP g_origCrashOnException = NULL;

static void minis_crashOnException(id self, SEL _cmd, NSException *exception) {
    if (exception != nil && exception != g_rethrownByAppKitHook && [NSThread isMainThread]) {
        NSLog(@"🛑 [UncaughtException] rethrowing so the crash report keeps the throw stack");
        g_rethrownByAppKitHook = exception;
        @throw exception;
    }
    ((void (*)(id, SEL, NSException *))g_origCrashOnException)(self, _cmd, exception);
}

static void install_appkit_exception_hook(void) {
    Class app = NSClassFromString(@"NSApplication");  // nil on iPhone / iPad
    if (!app) return;
    Method m = class_getInstanceMethod(app, NSSelectorFromString(@"reportException:"));
    if (m) g_origReportException = method_setImplementation(m, (IMP)minis_reportException);
    // Private and may disappear; without it the recording above still works.
    Method c = class_getClassMethod(app, NSSelectorFromString(@"_crashOnException:"));
    if (c) g_origCrashOnException = method_setImplementation(c, (IMP)minis_crashOnException);
}

#pragma mark - Install

@implementation CrashSignalHandler

+ (void)install {
    // [T-ios-mac-uncaught-nsexception] Idempotent. `install` is now called from
    // MinisApp.init() as well as CrashReporter.onAppLaunch(), and re-installing
    // would set g_prevExceptionHandler to OUR OWN handler — every uncaught
    // exception would then recurse into itself instead of reaching Apple's
    // reporter. The guard is deliberately not a dispatch_once: a failed first
    // attempt (no Application Support directory) should be retryable.
    static BOOL installed = NO;
    if (installed) return;

    // Compute path once
    NSArray<NSString *> *dirs = @[MinisApplicationSupportDirectory()];
    if (dirs.count == 0) return;
    installed = YES;
    NSString *path = [dirs[0] stringByAppendingPathComponent:@"last_crash_stack.txt"];
    strlcpy(g_crashStackPath, path.fileSystemRepresentation, sizeof(g_crashStackPath));

    // [T-crash-signal-refault] Pre-open the minimal-context file. The previous
    // run's context (if it crashed) is kept under `.prev` for CrashReporter to
    // fold into its report on this launch; this run starts a fresh file.
    NSString *contextPath = [dirs[0] stringByAppendingPathComponent:@"last_crash_context.txt"];
    NSString *prevContextPath = [dirs[0] stringByAppendingPathComponent:@"last_crash_context.prev.txt"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attrs = [fm attributesOfItemAtPath:contextPath error:nil];
    if (attrs && [attrs fileSize] > 0) {
        [fm removeItemAtPath:prevContextPath error:nil];
        [fm moveItemAtPath:contextPath toPath:prevContextPath error:nil];
    }
    g_contextFd = open(contextPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0644);
    // [FEAT-261107-03] The canaries, image ranges and TLV descriptors, plus a
    // copy of the fd, on a page that is read-only from here on.
    uint64_t sealStart = mach_absolute_time();
    // [FEAT-261107-04] Guard pages on unless the diagnostics switch (or a
    // `-diagGuardPagesDisabled YES` launch argument) turned them off.
    BOOL guardsOff = [NSUserDefaults.standardUserDefaults boolForKey:@"diagGuardPagesDisabled"];
    // [FEAT-261107-07] The fail-safe, before anything is made read-only: the
    // guard page crashes recorded for this build (another build's record is
    // dropped). The user's switch wins; the automatic one never changes it.
    // A build is its main image's UUID; the path is built in C (both cheap).
    char buildName[kGuardBuildLen];
    main_image_uuid_hex(buildName, sizeof(buildName));
    strlcpy(g_guardHitsPath, g_crashStackPath, sizeof(g_guardHitsPath));
    char *slash = strrchr(g_guardHitsPath, '/');
    if (slash) { slash[1] = '\0'; strlcat(g_guardHitsPath, "guard_hits.bin", sizeof(g_guardHitsPath)); }
    int hitsFd = slash ? open(g_guardHitsPath, O_RDWR | O_CREAT, 0644) : -1;
    GuardHitFile hits;
    int haveHits = guard_hits_read(hitsFd, &hits);
    if (haveHits && strncmp(hits.build, buildName, kGuardBuildLen) != 0) {
        ftruncate(hitsFd, 0);   // a new build starts with the pages on
        haveHits = 0;
    }
    uint32_t recentHits = 0;
    int autoReason = haveHits ? guard_auto_off_reason(&hits, buildName, (int64_t)time(NULL), &recentHits) : 0;
    char report[192] = "";
    if (autoReason) guard_report_text(report, sizeof(report), autoReason, recentHits, &hits);
    g_guardMode = guardsOff ? 1 : (autoReason ? 2 : 0);
    minis_diag_gauge_set(MinisDiagGaugeGuardMode, g_guardMode);
    minis_diag_gauge_set(MinisDiagGaugeGuardHits24h, recentHits);
    if (autoReason) {
        g_guardAutoReport = [NSString stringWithUTF8String:report];
        NSLog(@"[DiagCore] ⚠️ guard pages switched off for this build: %@", g_guardAutoReport);
    }
    diag_core_seal(g_contextFd, g_guardMode == 0 ? 1 : 0, buildName, hitsFd, report);
    { const DiagReg *r = diag_reg_get(NULL); g_guardPagesArmed = r ? (NSInteger)r->guardsArmed : 0; }
    uint64_t sealTicks = mach_absolute_time() - sealStart;
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    NSLog(@"[DiagCore] sealed in %llu us: %@", (unsigned long long)(sealTicks * tb.numer / tb.denom / 1000),
          [minis_canary_describe() stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet]);

    // Install signal handlers. We don't save previous handlers: ours always
    // ends with minis_signal_finish() (SIG_DFL, then re-fault or re-raise),
    // which lets ReportCrash (Mach exception port) capture the crash normally.
    // iSH's JIT handler is installed later on top of these and chains back
    // through minis_crash_signal_record() for threads it does not own.
    // [INV-261110-02] The main thread's own altstack (install runs first
    // thing in MinisApp.init, on the main thread), and SA_ONSTACK so a
    // handler runs on it when the main stack is exhausted. On a thread with
    // no altstack SA_ONSTACK changes nothing. SIGSTKSZ (128 KB) is what iSH
    // gives its threads; a full crash record was written within it on vphone
    // (FEAT-261110-02 report).
    if (pthread_main_np()) {
        g_mainAltstack = diag_thread_altstack_install(SIGSTKSZ);
        NSLog(@"[CrashSignalHandler] main thread altstack: %s",
              g_mainAltstack == 1 ? "installed" : g_mainAltstack == 2 ? "already present" : "FAILED");
    }
    int signals[] = { SIGABRT, SIGSEGV, SIGBUS, SIGTRAP, SIGFPE, SIGILL };
    for (int i = 0; i < 6; i++) {
        struct sigaction action = {0};
        action.sa_sigaction = crash_signal_handler;
        action.sa_flags = SA_SIGINFO | SA_ONSTACK;
        sigemptyset(&action.sa_mask);
        sigaction(signals[i], &action, NULL);
    }

    // Install NSException handler
    g_prevExceptionHandler = NSGetUncaughtExceptionHandler();
    NSSetUncaughtExceptionHandler(uncaught_exception_handler);
    install_appkit_exception_hook();
}

+ (NSInteger)guardPagesArmed {
    return g_guardPagesArmed;
}

// [INV-261110-02] H1: what the app was doing, as the NAME of a parked
// thread. A crash report (.ips, and the TestFlight crash log made from it)
// lists every thread with its name, read by the system after the crash - so
// it arrives even when no in-app handler ran and the user sends nothing.
// (A __DATA,__crash_info annotation was tried first: the crash reporter
// ignored it for non-Apple images on macOS 27 and iOS 26 - see the
// INV-261110-02 report.) Names are at most 63 bytes, so each field is short:
// "Minis pg=chat:1a2b3c4d lay=split pl=chat:e8123t45 top=AnimationKey ..."
// In order of importance: what does not fit is cut from the end.
enum { kCrashInfoFields = 6, kCrashInfoFieldLen = 24, kCrashInfoNameLen = 64 };
static const char *const kCrashInfoKeys[kCrashInfoFields] = { "page", "layout", "plist", "top", "sheet", "txn" };
static const char *const kCrashInfoShort[kCrashInfoFields] = { "pg", "lay", "pl", "top", "sh", "txn" };
static const size_t kCrashInfoMax[kCrashInfoFields] = { 16, 6, 18, 14, 10, 16 };
static char g_crashInfoFields[kCrashInfoFields][kCrashInfoFieldLen];
static char g_crashInfoName[kCrashInfoNameLen];
static os_unfair_lock g_crashInfoLock = OS_UNFAIR_LOCK_INIT;
static dispatch_semaphore_t g_crashInfoWake;

static void *crash_info_thread(void *arg) {
    (void)arg;
    pthread_setname_np("Minis");
    for (;;) {
        dispatch_semaphore_wait(g_crashInfoWake, DISPATCH_TIME_FOREVER);
        char name[kCrashInfoNameLen];
        os_unfair_lock_lock(&g_crashInfoLock);
        memcpy(name, g_crashInfoName, sizeof(name));
        os_unfair_lock_unlock(&g_crashInfoLock);
        pthread_setname_np(name);
    }
    return NULL;
}

void minis_crash_info_set_field(const char *key, const char *value) {
    if (!key) return;
    int idx = -1;
    for (int i = 0; i < kCrashInfoFields; i++) if (strcmp(key, kCrashInfoKeys[i]) == 0) idx = i;
    if (idx < 0) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_crashInfoWake = dispatch_semaphore_create(0);
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        pthread_attr_setstacksize(&attr, 64 * 1024);
        pthread_t t;
        pthread_create(&t, &attr, crash_info_thread, NULL);
        pthread_attr_destroy(&attr);
    });
    os_unfair_lock_lock(&g_crashInfoLock);
    char *field = g_crashInfoFields[idx];
    size_t n = 0;
    for (const char *p = value ?: ""; *p && n < kCrashInfoMax[idx]; p++) {
        unsigned char c = (unsigned char)*p;
        field[n++] = (c > 0x20 && c < 0x7f) ? (char)c : '_';
    }
    field[n] = '\0';
    size_t len = (size_t)snprintf(g_crashInfoName, kCrashInfoNameLen, "Minis");
    for (int i = 0; i < kCrashInfoFields && len < kCrashInfoNameLen - 1; i++) {
        if (g_crashInfoFields[i][0] == '\0') continue;
        int w = snprintf(g_crashInfoName + len, kCrashInfoNameLen - len, " %s=%s", kCrashInfoShort[i], g_crashInfoFields[i]);
        if (w > 0) len += (size_t)w;
    }
    os_unfair_lock_unlock(&g_crashInfoLock);
    dispatch_semaphore_signal(g_crashInfoWake);
}

+ (NSInteger)mainAltstackState {
    return g_mainAltstack;
}

+ (NSInteger)guardPagesMode {
    return g_guardMode;
}

+ (NSString *)guardPagesAutoOffReport {
    return g_guardAutoReport;
}

#if DEBUG
+ (void)guardSelfTestWrite:(NSInteger)index {
    const DiagReg *r = diag_reg_get(NULL);
    if (!r) return;
    NSInteger seen = 0;
    for (uint32_t i = 0; i < r->nguards && i < 4; i++) {
        if (!r->guards[i].armed) continue;
        if (seen++ == index) { ((volatile uint8_t *)r->guards[i].lo)[0x10] = 1; return; }
    }
}

// [INV-261110-02] Tests only: run the calling thread off its stack.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Winfinite-recursion"
__attribute__((noinline)) static int debug_overflow_recurse(volatile char *prev, int depth) {
    volatile char frame[512];
    frame[0] = (char)depth;
    frame[511] = prev ? prev[0] : 0;
    return debug_overflow_recurse(frame, depth + 1) + frame[1];
}
#pragma clang diagnostic pop

+ (void)debugOverflowCurrentThread {
    debug_overflow_recurse(NULL, 0);
}
#endif

+ (void)resetGuardPagesAutoOff {
    if (g_guardHitsPath[0] == '\0') return;
    int fd = open(g_guardHitsPath, O_WRONLY | O_TRUNC);
    if (fd >= 0) close(fd);
    NSLog(@"[DiagCore] guard page crash record cleared: the pages are on again at the next launch");
}

+ (NSString *)crashStackPath {
    if (g_crashStackPath[0] == '\0') return @"";
    return [NSString stringWithUTF8String:g_crashStackPath];
}

+ (NSString *)previousCrashContextPath {
    NSArray<NSString *> *dirs = @[MinisApplicationSupportDirectory()];
    if (dirs.count == 0) return @"";
    return [dirs[0] stringByAppendingPathComponent:@"last_crash_context.prev.txt"];
}

@end
