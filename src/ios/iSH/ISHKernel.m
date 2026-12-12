//
//  ISHKernel.m
//  MinisApp
//
//  Objective-C wrapper for iSH kernel initialization and control
//

#import "ISHKernel.h"
#import "CurrentRoot.h"
#import "../Diagnostics/CrashSignalHandler.h"   // minis_crash_signal_record
#import "../Diagnostics/CrashSignalPolicy.h"    // minis_signal_finish
#import "Minis-Swift.h"   // MinisContainerDns (ContainerDnsSettings, NetworkMonitor.swift)

// [T-ios-aojit] AOT runtime entry points (deps/ish asbestos/guest-arm64/jit.h,
// which is not part of the copied headers). libish is built with -Djit=true
// -Djit_emit=false, so these always exist.
int jit_control(const char *cmd, size_t len);
size_t jit_describe(char *buf, size_t size);
static NSString *const AOJITEnabledDefaultsKey = @"aojitEnabled";
// [GH#175] For sizeof(sockaddr_un.sun_path) — the Darwin HOST limit that
// iSH's unchecked sprintf in fs/sock.c writes into. Safe to include here:
// this file does not pull in ish/fs/sock.h, so there is no clash with iSH's
// guest-ABI socket structs.
#include <sys/un.h>
#include <mach/mach.h>
#include "ish/kernel/init.h"
#include "ish/kernel/task.h"
#include "ish/kernel/calls.h"
#include "ish/kernel/fs.h"
#include "ish/fs/fake.h"
#include "ish/fs/tty.h"
#include "ish/fs/dev.h"
#include "ish/fs/devices.h"
#include "ish/fs/path.h"
#include "ish/fs/fd.h"
#include "ish/emu/cpu.h"
#include "ish/kernel/mm.h"
#include "ish/kernel/freeze_watch.h"   // [T-ish-freeze-watch]
#import "ISHShellExecutor.h"            // ISHShellSpawnPendingSinceNs
#include <os/proc.h>
#include <pthread.h>
#include <sys/mman.h>
#include <stdatomic.h>
#include <stdlib.h>     // realpath
#include <errno.h>
#include <sys/syslimits.h> // PATH_MAX
#include <signal.h>
#include <setjmp.h>
#include <unistd.h>     // usleep
#import <mach/mach.h>   // task_info / TASK_VM_INFO (phys_footprint)

/// Bytes this process can still allocate: the jetsam budget on iOS
/// (`os_proc_available_memory`, 0 when unknown). macOS has no per-process
/// budget, so it reports the system's free, inactive and purgeable memory.
#if TARGET_OS_IOS
#include <os/proc.h>
#endif
static size_t ish_available_memory(void) {
#if TARGET_OS_IOS
    return os_proc_available_memory();
#else
    vm_statistics64_data_t vm;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vm, &count) != KERN_SUCCESS) return 0;
    return (size_t)(vm.free_count + vm.inactive_count + vm.purgeable_count) * (size_t)vm_kernel_page_size;
#endif
}
#include <execinfo.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <resolv.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import "NativeOffloadUtils.h"
#import "MinisAppDirectories.h"
#import "FFmpegOffload.h"
#import "CalendarOffload.h"
#import "LocationOffload.h"
#import "WeatherOffload.h"
#import "VisionOffload.h"
#import "OpenOffload.h"
#import "ClipboardOffload.h"
#import "HealthKitOffload.h"
#import "PhotosOffload.h"
#import "MapsOffload.h"
#import "NLPOffload.h"
#import "AlarmOffload.h"
#import "MediaOffload.h"
#import "SpeakOffload.h"
#import "SpeechOffload.h"
#import "DeviceOffload.h"
#import "HomeKitOffload.h"
#import "NotificationOffload.h"
#import "PlayerOffload.h"
#import "ModelUseOffload.h"
#import "RemindersOffload.h"
#import "BluetoothOffload.h"
#import "NFCOffload.h"
#import "SessionsOffload.h"
#import "ConfigOffload.h"
#import "BonjourOffload.h"
#import "ScheduledOffload.h"
#import "BrowserUseOffload.h"
#import "DebugOffload.h"

NSNotificationName const ISHProcessExitedNotification = @"ISHProcessExited";
NSNotificationName const ISHTerminalOutputNotification = @"ISHTerminalOutput";

// Global reference to shared instance for C callbacks
static ISHKernel *g_sharedKernel = nil;

// External hooks
extern void (*exit_hook)(struct task *task, int code);

// [T-ios-ish-af-unix-sandbox GH#175] iSH translates every guest AF_UNIX address
// into a real HOST path `<sock_tmp_prefix><pid>.<socket_id>` and binds that
// (fs/sock.c). The compiled-in default is "/tmp/ishsock" — the iOS host /tmp,
// which is outside the App sandbox. See setUpUnixSocketPrefix for the full story.
extern const char *sock_tmp_prefix;

#pragma mark - Fork memory guard

// [fork-guard] Stall guest fork() while the app's memory footprint is too high.
//
// Every guest process lives inside Minis.app's own address space, so a burst
// like `xargs -P 15` running 32MB Go binaries adds ~480MB to the app's iOS
// footprint and gets the whole app SIGKILLed by Jetsam.
//
// We measure phys_footprint (TASK_VM_INFO) — the metric Jetsam actually uses to
// decide what to kill. An earlier version of this guard used
// os_proc_available_memory() (remaining headroom) with a 400MB reserve, but on
// an 8GB device the per-process limit is ~1.5-2GB, so headroom never fell
// anywhere near 400MB and the guard never fired once. Measuring what we have
// spent, not what is nominally left, is the check that trips in practice.
//
// We *block* rather than returning _EAGAIN: busybox xargs (what the Alpine
// rootfs ships) does not retry a failed fork — it calls bb_simple_perror_msg
// and exits 126, silently dropping that work item. Blocking the forking thread
// applies the same backpressure without losing work: the guest simply sees a
// slow fork() and the burst self-throttles to what the device can sustain.
//
// Safe to block here: sys_clone calls the guard before task_create_ and holds
// no kernel locks at that point (pids_lock is taken later), and it runs on the
// guest thread that asked to fork, so only that thread waits.
//
// [T-ish-forkguard-stall] THRESHOLD AND GATING, after a field report of every
// trivial guest command (`true`, `echo hi`) taking a flat ~10s.
//
// The 500MB ceiling this replaces was derived in 59714a04 from a single
// `xargs -P 10` stress run that peaked at ~317MB, with a crash at ~358MB. That
// commit's own closing note — "Still unverified on device: whether the guard
// now actually engages ... That test is what would confirm the threshold is
// right" — is exactly what went wrong: the number was never checked against
// ordinary steady-state use on a large device.
//
// Two independent defects, both visible in field logs:
//
// 1. A DEVICE-INDEPENDENT CEILING against a device-dependent limit. Jetsam's
//    per-process budget scales with installed RAM, but 500MB did not. On a 4GB
//    iPhone 11 the app idles at 84-145MB and the guard never fires; on a 12GB
//    device it idles at 885MB-1.0GB and the guard fires on EVERY fork. Same
//    binary, same workload, opposite behaviour — the ceiling was calibrated on
//    one device class and silently mis-set for the other. Scaling off physical
//    RAM restores the intent (engage before the kill zone, stay out of the way
//    below it) on both.
//
// 2. A WAIT THAT NEVER DENIES ANYTHING. On timeout the guard logs and forks
//    anyway, by design — busybox xargs would drop the work item on a failed
//    fork. But that makes the 10s a pure delay, not backpressure: with a
//    footprint that is high because the app legitimately holds that much (not
//    because a burst is in flight), nothing is going to fall in 10s, so every
//    fork pays the full penalty and then proceeds regardless. Field log: 272
//    stalls, every one of them a timeout ending in "allowing fork anyway".
//
// The fix keeps the guard's real purpose — throttling a *burst* that is
// actively inflating the footprint — and drops the cost when there is no burst:
//
//   - Gate on system memory PRESSURE first. Waiting is only meaningful when the
//     OS is actually short of memory; the field logs show pressure=normal with
//     3-4.5GB free the entire time the guard was stalling. Under normal
//     pressure we allow immediately.
//   - Scale the footprint ceiling to the device, so "high for this hardware"
//     means the same thing everywhere.
//   - Cap the wait at 2s. The guard exists to let *exiting* guest processes
//     return memory; that happens in hundreds of milliseconds or not at all,
//     and since a timeout forks anyway, a longer wait buys nothing.
//
// Threads are exempt (handled in sys_clone) since they add no separate address
// space.
//
// Ceiling = 25% of physical RAM, clamped to [500MB, 2GB]:
//   4GB device  -> 1.0GB   (idle 84-145MB, so still far below — no change in
//                           behaviour for the class where the guard was quiet)
//   8GB device  -> 2.0GB   (clamp)
//   12GB device -> 2.0GB   (clamp; idle 885MB-1.0GB now sits below it)
// The lower clamp keeps a small device from setting a ceiling so low that
// ordinary operation trips it; the upper clamp keeps a large device from
// setting one so high the guard can never engage before Jetsam does.
#define MINIS_FORK_GUARD_FOOTPRINT_FRACTION 4          // 1/4 of physical RAM
#define MINIS_FORK_GUARD_FLOOR_BYTES   (500ULL * 1024 * 1024)
#define MINIS_FORK_GUARD_CEIL_BYTES    (2048ULL * 1024 * 1024)
#define MINIS_FORK_GUARD_POLL_US       (50 * 1000)     // 50ms between checks
#define MINIS_FORK_GUARD_MAX_WAIT_US   (2 * 1000000)   // give up after 2s

static atomic_ullong g_fork_guard_stalls = 0;

// System-wide memory pressure, kept current by a dispatch source (0 = normal,
// non-zero = warn/critical). Mirrors the mechanism HangDetector.m uses for its
// [MemMonitor] readout; a private source is used rather than reaching into that
// file's statics so the two stay independent.
static atomic_uint_fast32_t g_fork_guard_pressure = ATOMIC_VAR_INIT(0);
static dispatch_source_t g_fork_guard_pressure_source = nil;

// Footprint ceiling for this device, computed once at install.
static uint64_t g_fork_guard_max_footprint = MINIS_FORK_GUARD_FLOOR_BYTES;

static uint64_t minis_fork_guard_compute_ceiling(void) {
    uint64_t ram = [NSProcessInfo processInfo].physicalMemory;
    if (ram == 0)
        return MINIS_FORK_GUARD_FLOOR_BYTES;
    uint64_t ceiling = ram / MINIS_FORK_GUARD_FOOTPRINT_FRACTION;
    if (ceiling < MINIS_FORK_GUARD_FLOOR_BYTES)
        ceiling = MINIS_FORK_GUARD_FLOOR_BYTES;
    if (ceiling > MINIS_FORK_GUARD_CEIL_BYTES)
        ceiling = MINIS_FORK_GUARD_CEIL_BYTES;
    return ceiling;
}

static void minis_fork_guard_start_pressure_source(void) {
    if (g_fork_guard_pressure_source != nil)
        return;
    g_fork_guard_pressure_source = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
        DISPATCH_MEMORYPRESSURE_NORMAL | DISPATCH_MEMORYPRESSURE_WARN |
        DISPATCH_MEMORYPRESSURE_CRITICAL,
        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    if (g_fork_guard_pressure_source == nil)
        return;
    dispatch_source_set_event_handler(g_fork_guard_pressure_source, ^{
        unsigned long flags = dispatch_source_get_data(g_fork_guard_pressure_source);
        uint32_t level = 0;
        if (flags & DISPATCH_MEMORYPRESSURE_CRITICAL) level = 2;
        else if (flags & DISPATCH_MEMORYPRESSURE_WARN) level = 1;
        atomic_store_explicit(&g_fork_guard_pressure, level, memory_order_relaxed);
    });
    dispatch_resume(g_fork_guard_pressure_source);
}

// Current phys_footprint in bytes, or 0 if unavailable. Matches the TASK_VM_INFO
// pattern already used by HangDetector.m and BrowserResourceMonitor.swift.
// [T-resource-diag] Counters live in Swift (ResourceDiagnostics); declared here
// rather than imported so this file keeps its current include set and the call
// stays a direct C call on the guest-fork path.
extern void minis_diag_note_guest_fork(void);
extern void minis_diag_note_task_info_call(void);

static uint64_t minis_read_phys_footprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    // [T-resource-diag] Counted at the ONLY place the guard issues a MIG RPC.
    // The port crash happened because this ran once per guest fork; the
    // counter is what will show that coupling returning, since taskInfoCalls
    // tracking guestForks 1:1 is precisely the regression signature.
    minis_diag_note_task_info_call();
    kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO,
                                 (task_info_t) &info, &count);
    if (kr != KERN_SUCCESS)
        return 0;
    return (uint64_t) info.phys_footprint;
}

// [T-ish-forkguard-port-exhaustion] Cached footprint, refreshed at most once per
// MINIS_FORK_GUARD_FOOTPRINT_TTL_NS.
//
// `task_info` is a MIG call, and MIG obtains a per-thread Mach reply port via
// `mig_get_reply_port`. The guard runs on the CALLING GUEST THREAD inside
// sys_clone, and iSH creates one detached pthread per guest task
// (deps/ish/kernel/task.c:243), so a fork-heavy workload burns through
// thousands of short-lived threads — each one allocating a fresh reply port the
// first time it touches MIG.
//
// Those ports are only reclaimed when the thread's port set is torn down, which
// for detached threads the system does lazily. With concurrent sub agents each
// running their own shell pipelines the allocation rate outruns reclamation,
// and the process is killed with EXC_RESOURCE / PORT_SPACE "Exceeded
// system-wide per-process Port Limit" (114835 ports) — three such reports on
// 2026-09-15, two landing exactly in minis_fork_memory_guard -> task_info, with
// guest thread ids already past 16000.
//
// Caching breaks the coupling between fork RATE and MIG call rate: the value is
// only re-read when it is actually stale, so most forks never touch MIG at all
// and short-lived guest threads exit without ever allocating a reply port. A
// slightly stale footprint is fine for this guard — it is a coarse ceiling
// check, it already tolerates a 0 ("unknown") reading by allowing the fork, and
// 250ms is far shorter than the memory swings it is meant to catch.
#define MINIS_FORK_GUARD_FOOTPRINT_TTL_NS (250ull * NSEC_PER_MSEC)

static _Atomic uint64_t g_fork_guard_footprint_cached = 0;
static _Atomic uint64_t g_fork_guard_footprint_stamp = 0;   // mach_absolute_time units

static uint64_t minis_current_phys_footprint(void) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&tb); });

    uint64_t now = mach_absolute_time();
    uint64_t stamp = atomic_load_explicit(&g_fork_guard_footprint_stamp, memory_order_relaxed);
    if (stamp != 0 && tb.denom != 0) {
        uint64_t elapsed_ns = ((now - stamp) * tb.numer) / tb.denom;
        if (elapsed_ns < MINIS_FORK_GUARD_FOOTPRINT_TTL_NS)
            return atomic_load_explicit(&g_fork_guard_footprint_cached, memory_order_relaxed);
    }

    uint64_t footprint = minis_read_phys_footprint();
    atomic_store_explicit(&g_fork_guard_footprint_cached, footprint, memory_order_relaxed);
    atomic_store_explicit(&g_fork_guard_footprint_stamp, now, memory_order_relaxed);
    return footprint;
}

static int minis_fork_memory_guard(void) {
    // [T-resource-diag] Every guest fork/clone passes through here, so this is
    // the fork RATE the port-exhaustion diagnosis needed and never had.
    minis_diag_note_guest_fork();

    // A 0 reading means task_info failed; treat that as "no information" and
    // allow the fork rather than stalling every process spawn.
    uint64_t footprint = minis_current_phys_footprint();
    if (footprint == 0 || footprint < g_fork_guard_max_footprint)
        return 0;

    // [T-ish-forkguard-stall] Above the ceiling, but is the SYSTEM actually
    // short of memory? Waiting only helps when memory is genuinely contended;
    // a high footprint under normal pressure just means the app legitimately
    // holds that much, and nothing is going to hand it back inside the wait.
    // The field logs are unambiguous on this: every one of the 272 stalls ran
    // with pressure=normal and 3-4.5GB free, waited the full timeout, and then
    // forked anyway. Allowing immediately here is what removes the per-fork
    // penalty; the wait below is preserved for the case it was written for —
    // real pressure, where backing off can let exiting processes return memory.
    // A dispatch memory-pressure source only fires on TRANSITIONS, so if the
    // system was already under pressure when the source was created we may not
    // have been told yet and would read a stale 0. Treat a footprint far past
    // the ceiling as its own evidence of trouble and fall back to the wait,
    // independent of what the source has reported. Without this the guard
    // would be fully disabled in exactly the situation it exists for: a burst
    // that inflates the footprint faster than pressure notifications arrive.
    uint32_t pressure = atomic_load_explicit(&g_fork_guard_pressure, memory_order_relaxed);
    BOOL farOverCeiling = footprint > g_fork_guard_max_footprint +
                                      (g_fork_guard_max_footprint / 2);   // 1.5x
    if (pressure == 0 && !farOverCeiling)
        return 0;

    uint64_t n = atomic_fetch_add_explicit(&g_fork_guard_stalls, 1, memory_order_relaxed) + 1;
    uint64_t first_footprint = footprint;
    useconds_t waited_us = 0;

    // Wait for the footprint to fall as earlier guest processes exit. Bounded so
    // a workload whose memory never comes back stalls briefly instead of hanging.
    while (waited_us < MINIS_FORK_GUARD_MAX_WAIT_US) {
        usleep(MINIS_FORK_GUARD_POLL_US);
        waited_us += MINIS_FORK_GUARD_POLL_US;

        // [T-ish-forkguard-port-exhaustion] Deliberately the UNCACHED read: the
        // whole point of this loop is to observe the footprint FALLING, and a
        // cached value would make it spin out its full timeout without ever
        // seeing the change. The cache exists to keep the common path (a fork
        // that is nowhere near the ceiling) off MIG entirely; this path already
        // sleeps between polls, so its MIG rate is bounded by the poll interval
        // rather than by the fork rate. Refresh the cache while we are here so
        // concurrent forks see the new value.
        footprint = minis_read_phys_footprint();
        atomic_store_explicit(&g_fork_guard_footprint_cached, footprint, memory_order_relaxed);
        atomic_store_explicit(&g_fork_guard_footprint_stamp, mach_absolute_time(), memory_order_relaxed);

        // Pressure clearing is the signal we were waiting for, so stop waiting
        // even if our own footprint is unchanged. Guarded by the same 1.5x
        // check as the entry test: when we got here on the far-over-ceiling
        // path (pressure never reported), a still-0 pressure reading is not
        // news and must not short-circuit the wait on the first poll.
        if (atomic_load_explicit(&g_fork_guard_pressure, memory_order_relaxed) == 0 &&
            footprint <= g_fork_guard_max_footprint + (g_fork_guard_max_footprint / 2))
            return 0;
        if (footprint == 0 || footprint < g_fork_guard_max_footprint) {
            // Log the first stall of a burst and then every 64th, so a throttled
            // workload doesn't flood the log through LoggingManager.
            if (n == 1 || (n % 64) == 0) {
                NSLog(@"ISHKernel: [ForkGuard] fork resumed after %ums — footprint %.1fMB -> %.1fMB (stalls=%llu)",
                      waited_us / 1000, (double) first_footprint / (1024.0 * 1024.0),
                      (double) footprint / (1024.0 * 1024.0), n);
            }
            return 0;
        }
    }

    // Timed out. Allowing the fork risks Jetsam, but denying it would make
    // busybox xargs drop the work item outright — a silent wrong answer is
    // worse than a risky one, so allow it and leave a loud trace.
    NSLog(@"ISHKernel: [ForkGuard] WARNING timed out after %ums with footprint still %.1fMB "
          @"(max %.0fMB, pressure=%u) — allowing fork anyway (stalls=%llu)",
          waited_us / 1000, (double) footprint / (1024.0 * 1024.0),
          (double) g_fork_guard_max_footprint / (1024.0 * 1024.0), pressure, n);
    return 0;
}

#pragma mark - JIT Crash Recovery Handler

// Thread-local JIT recovery state (defined in asbestos.c)
extern __thread volatile sig_atomic_t in_jit;
// Set when an iSH thread starts; never set on any other thread.
extern __thread int ish_thread_marker;
extern __thread volatile uint64_t jit_saved_pc;
// The fiber_frame (cpu_state at offset 0) of the run in progress; set beside
// in_jit by libish (asbestos.c). [T-ish-jit-recovery-frame-check]
extern __thread void *volatile jit_frame;

// Assembly trampoline: returns INT_JIT_CRASH via fiber_exit (defined in entry.S)
extern void jit_crash_trampoline(void);

// Diagnostics handle_interrupt reads after a recovered fault (defined in calls.c).
extern __thread volatile uint64_t jit_last_host_fault;
extern __thread volatile uint64_t jit_last_x7;
extern __thread volatile uint64_t jit_last_x10;
extern __thread volatile int jit_crash_count;

// Native (AOT/JIT) code keeps pinned guest registers only in host registers;
// copy them back before the block re-runs. Lives in libish_emu (jit.c) and is
// a no-op while no native code is loaded. Weak, so a libish built without
// -Djit still links.
extern bool jit_crash_sync(void *ucontext) __attribute__((weak_import));

#if TARGET_OS_OSX
// [FEAT-261027-17] iSH for Mac (deps/ish-macos): the JIT's fastmem window is
// protected per page on purpose, and the libish handler for those faults
// must see SIGSEGV / SIGBUS first. Weak, so a libish without it (the tree the
// Mac used before) still links: MinisMac passes -Wl,-U,_jit_fastmem_fault,
// and then the pointer is NULL. The VM engine keeps fastmem off, so there it
// returns false at once.
extern bool jit_fastmem_fault(void *ucontext) __attribute__((weak_import));
// Which engine runs guest code (kernel/hvf.h), declared here rather than
// included, weak for the same reason (-Wl,-U for both). The first call to
// either decides the engine, reading ISH_HVF once.
extern bool hvf_on(void) __attribute__((weak_import));
extern size_t hvf_describe(char *buf, size_t size) __attribute__((weak_import));

bool ISHEngineIsVM(void) { return hvf_on != NULL && hvf_on(); }

// libish's account of the VM (/proc/ish/hvf): the ASID width in it is only
// known once a guest thread has had a vCPU, so in the VM the full text goes to
// the log once, after the first command has run (handle_process_exit).
static void log_vm_engine_details_once(void) {
    static atomic_bool logged = false;
    if (!hvf_describe || !ISHEngineIsVM() || atomic_exchange(&logged, true))
        return;
    char engine[1024];
    hvf_describe(engine, sizeof engine);
    NSLog(@"ISHKernel: after the first command: %s", engine);
}
#endif

// [T-jit-recovery-offsets] Field offsets come from the cpu-offsets.h that meson
// generated for the SAME libish build this app links (build_ish.sh copies it
// next to the other ish headers). They used to be hand-copied literals
//   pc 272, segfault_addr 832, segfault_was_write 840, jit_exit_sp 920
// while the iOS build's structs say 272 / 840 / 848 / 952. deps/ish/main.c
// fixed the same drift for the CLI on 2026-08-22 (f7b0a737); this copy was
// missed. The damaging one is jit_exit_sp: recovery restored SP from the
// wrong slot, `fiber_exit + 4` (`ldr lr, [sp, #0x60]`) faulted on it, and
// with SP pointing nowhere XNU could not push the second signal frame, so it
// killed the whole process with SIGILL ("trashed its stack"). That is
// EXC_CRASH (SIGILL) attributed to the idle main thread, with a guest thread
// parked at fiber_exit+4 <- handle_miss_* (1.15 build 4, 2026-09-29 17:20 and
// 17:22, both during `ldid`).
#include "ish/cpu-offsets.h"
#define CRASH_CPU_pc                  CPU_pc
#define CRASH_CPU_segfault_addr       CPU_segfault_addr
#define CRASH_CPU_segfault_was_write  CPU_segfault_was_write
#define CRASH_LOCAL_jit_exit_sp       LOCAL_jit_exit_sp

/// Handles SIGSEGV/SIGBUS from JIT code (stale TLB pointers from concurrent CoW).
/// Uses ucontext PC manipulation to redirect to jit_crash_trampoline.
/// [T-crash-signal-refault] The handlers that were installed for these signals
/// before ours (the app's CrashSignalHandler), so a signal from a thread that is
/// not an iSH thread still reaches the app's crash record instead of being
/// swallowed by the override.
static struct sigaction g_prev_crash_actions[NSIG];

// [T-crash-quickaction-tlv] Canaries around this file's statics in __bss.
// Crash 2026-10-05 19:21 (1.15, iOS 27.0.1, voice input + several streaming
// replies): THREE unrelated words in the app's __DATA had reverted to zero -
// QuickActionWorkflow.shared's once token and its type-metadata cache (both
// set at launch by ContentView.body; the crash stack re-ran their
// initialisation two hours later), and the TLV descriptor thunk of `in_jit`
// (x8 = 0 at a `blr x8` with x0 = the descriptor). All three sit within
// ~50 KB of where this file's static 128 KB signal altstack used to be
// (__thread_vars just below it, Swift __bss just above). The pattern is set
// at install and checked by a timer, so the next occurrence is logged with a
// timestamp instead of surfacing hours later as an unrelated crash.
#define BSS_CANARY_PATTERN 0x4d494e4953424453ULL   /* "MINISBDS" */
static void jit_crash_handler(int sig, siginfo_t *info, void *ctx);
static volatile uint64_t g_bss_canary_before[2];
static volatile uint64_t g_bss_canary_after[2];

// [FIX-261104-35] Crash 2026-11-04 16:45 (1.16(1) Debug, iOS 27.2, 3 h after
// launch, streaming): a Swift cooperative thread faulted in
// _swift_updateClassMetadataImpl while re-initialising the type metadata of
// StreamStallWatchdog.Waiter. Waiter is allocated for every streamed event, so
// its metadata was complete hours earlier; the cache had been ZEROED. The
// handler then read `in_jit` and jumped to PC 0 (x0 = the in_jit TLV
// descriptor, x8 = 0): the __thread_vars thunks were zeroed too. Meanwhile
// another thread was in BoringSSL SSL_free -> OPENSSL_free -> __bzero, as in the
// earlier occurrences. The report then shows only "PC 0 / CODESIGNING Invalid
// Page", which hides the real fault.
//
// Before the handler reads any `__thread` variable, it checks that each
// descriptor's thunk is still set. The descriptor address is loaded the way
// clang loads it for an access (TLVP page + offset), but the thunk is NOT
// called. A zeroed thunk means this file's own thread-locals can no longer be
// read. The signal then goes to the handler installed before ours, which
// touches no TLS, and the system records the real fault.
// BEGIN TlvThunkGuard
/// A Mach-O thread-local descriptor (dyld's TLVDescriptor).
struct tlv_descriptor_view { void *volatile thunk; unsigned long key; unsigned long offset; };
#if defined(__aarch64__)
#define TLV_DESCRIPTOR_OF(sym) ({ \
    const struct tlv_descriptor_view *d_; \
    __asm__ volatile("adrp %0, _" #sym "@TLVPPAGE\n\tldr %0, [%0, _" #sym "@TLVPPAGEOFF]" : "=r"(d_)); \
    d_; })
#endif
/// Whether every descriptor still has its thunk. Async-signal-safe: loads only.
static inline bool tlv_descriptors_intact(const struct tlv_descriptor_view *const *descs, int n) {
    for (int i = 0; i < n; i++) {
        if (descs[i] == NULL || descs[i]->thunk == NULL) return false;
    }
    return true;
}
// END TlvThunkGuard

/// The thread-locals jit_crash_handler reads (it reads none on the main thread).
static bool jit_handler_tlv_intact(void) {
#if defined(__aarch64__)
    const struct tlv_descriptor_view *const descs[] = {
        TLV_DESCRIPTOR_OF(in_jit), TLV_DESCRIPTOR_OF(jit_frame), TLV_DESCRIPTOR_OF(jit_saved_pc),
        TLV_DESCRIPTOR_OF(jit_last_host_fault), TLV_DESCRIPTOR_OF(jit_last_x7),
        TLV_DESCRIPTOR_OF(jit_last_x10), TLV_DESCRIPTOR_OF(jit_crash_count),
        TLV_DESCRIPTOR_OF(ish_thread_marker),
    };
    return tlv_descriptors_intact(descs, (int)(sizeof descs / sizeof descs[0]));
#else
    return true;
#endif
}

/// Hand a crash signal from a thread iSH does not own to the handler that was
/// installed before ours (the app's crash record), then end it so the system
/// records the REAL exception (a synchronous fault re-faults under SIG_DFL).
/// Touches no thread-local storage.
static void jit_forward_non_ish_signal(int sig, siginfo_t *info, void *ctx) {
    // [T-crash-signal-refault] Not an iSH thread (UI, Swift tasks,
    // networking). Hand the signal to the handler that was installed
    // before ours - the app's crash record (minimal context + stack) -
    // then end it so the system sees the REAL exception: a synchronous
    // fault returns with SIG_DFL and re-faults into EXC_BAD_ACCESS /
    // EXC_BREAKPOINT with its address; only a sent signal is re-raised.
    // The old SIG_DFL + raise() reported every fault as EXC_CRASH with
    // codes 0 and far 0, and skipped the app's record entirely.
    if (sig > 0 && sig < NSIG) {
        // [FIX-261107-06] An empty entry is recorded too: g_prev_crash_actions
        // sits in __bss, and the wipe behind the PC 0 crashes zeroes it.
        // minis_crash_signal_record runs at most once per process.
        struct sigaction *prev = &g_prev_crash_actions[sig];
        if (prev->sa_sigaction != jit_crash_handler) {
            minis_crash_signal_record(sig, info, ctx, "ish-chained");
        }
    }
    minis_signal_finish(sig, info, ctx);
}

static void jit_crash_handler(int sig, siginfo_t *info, void *ctx) {
    // [T-crash-quickaction-tlv] The main thread is never an iSH thread: forward
    // before touching any `__thread` variable. Reading `in_jit` /
    // `ish_thread_marker` calls the TLV descriptor's thunk; in the 2026-10-05
    // crash that thunk had been zeroed, so the handler itself jumped to 0x0
    // and the report showed only "PC 0 / CODESIGNING Invalid Page" instead of
    // the real fault in the main thread.
    if (pthread_main_np()) {
        jit_forward_non_ish_signal(sig, info, ctx);
        return;
    }
    // [FEAT-261107-04] A write into a read-only guard page is the stray write
    // the pages exist to catch, even from JIT / gadget code: never treat it as
    // a guest fault to recover. Record it (the writer's registers and frames)
    // and end with the real exception. Registry reads only, no thread-locals.
    if ((sig == SIGSEGV || sig == SIGBUS) && info && minis_guard_hit(info->si_addr)) {
        minis_crash_signal_record(sig, info, ctx, "ish-guard-page");
        minis_signal_finish(sig, info, ctx);
        return;
    }
    // [FIX-261104-35] Same for any thread once the __thread_vars thunks read 0:
    // reading in_jit would jump to 0x0 and bury the real fault (see
    // TlvThunkGuard). An iSH thread can then no longer be told apart or
    // recovered either, so the app ends with the real exception on record.
    //
    // [FIX-261107-06] Every TLV descriptor of the image, not only the eight
    // this handler reads: the libish code it calls next (fastmem, recovery,
    // printk) reads others such as `current`. And record directly: the
    // forwarding path checks g_prev_crash_actions, which sits in __bss and is
    // wiped by the same write, so it would skip the record.
    if (!jit_handler_tlv_intact() || minis_tlv_state() == 0) {
        static const char zeroed[] =
            "\n=== [BssCanary] crash signal with zeroed __thread_vars thunks: forwarded without reading TLS ===\n";
        write(STDERR_FILENO, zeroed, sizeof(zeroed) - 1);
        minis_crash_signal_record(sig, info, ctx, "ish-tlv-damaged");
        minis_signal_finish(sig, info, ctx);
        return;
    }
#if TARGET_OS_OSX
    // [FEAT-261027-17] A fastmem fault is not a crash: libish opens the page
    // or moves pc to the access's slow path, and the native code goes on.
    // Without this, the first one after a fall back to the JIT (no hypervisor
    // entitlement, ISH_HVF=0, more guest threads than vCPUs) was handled as a
    // crash.
    if ((sig == SIGSEGV || sig == SIGBUS) && jit_fastmem_fault && jit_fastmem_fault(ctx))
        return;
#endif
#ifdef __aarch64__
    if ((sig == SIGSEGV || sig == SIGBUS) && in_jit) {
        ucontext_t *uc = (ucontext_t *)ctx;

        // _cpu is in x1 — pointer to cpu_state within fiber_frame
        uint64_t cpu_ptr = uc->uc_mcontext->__ss.__x[1];

        // [T-ish-jit-recovery-frame-check] in_jit covers the C helpers the
        // gadgets call too (tlb_handle_miss -> mem_ptr -> malloc), and they
        // reuse x1 for arguments - there it holds a guest address, not the
        // cpu. A host fault in that code used to be "recovered" by reading
        // exit_sp through x1 and writing the fault into x1+272/840/848, i.e.
        // into whatever host memory that number happened to name. Only a
        // fault with x1 == this run's frame is a gadget/native fault we can
        // unwind; anything else falls through to the parked-thread path.
        if (cpu_ptr == 0 || cpu_ptr != (uint64_t)jit_frame) {
            char fmsg[160];
            int flen = snprintf(fmsg, sizeof(fmsg),
                "\n=== iSH JIT recovery refused: x1 0x%llx is not the run's frame 0x%llx (host fault in a helper) ===\n",
                (unsigned long long)cpu_ptr, (unsigned long long)(uint64_t)jit_frame);
            write(STDERR_FILENO, fmsg, flen);
            goto not_recoverable;
        }

        // [T-jit-recovery-offsets] Never resume on a stack pointer that is not
        // this thread's: a bad one faults again with nowhere to put the signal
        // frame, and XNU then kills the WHOLE app (SIGILL). fiber_enter saved
        // exit_sp at or above the frames we are unwinding, so it must be
        // 16-byte aligned and lie in [current sp, top of this thread's stack].
        // If not, fall through and park only this guest thread (below).
        //
        // [T-ish-jit-recovery-equal-sp] The lower bound is inclusive: exit_sp
        // is sp right after fiber_enter's prologue, and gadgets run on that
        // same sp (only a few, e.g. the crypto ones, push below it). So a
        // fault inside an ordinary gadget has cur_sp == exit_sp. The old
        // strict `>` refused exactly that case - a JVM writing hs_err probes a
        // PROT_NONE page, the host SIGBUS lands in a gadget - and every refusal
        // parked the thread forever while it held the mm read lock, so other
        // threads' mmap waited on the write lock and kill -9 could not reap it.
        uint64_t exit_sp = *(uint64_t *)(cpu_ptr + CRASH_LOCAL_jit_exit_sp);
        uint64_t cur_sp = uc->uc_mcontext->__ss.__sp;
        uint64_t stack_top = (uint64_t)pthread_get_stackaddr_np(pthread_self());
        bool sp_ok = exit_sp != 0 && (exit_sp & 0xf) == 0
            && exit_sp >= cur_sp && exit_sp <= stack_top;
        if (sp_ok) {
            if (jit_crash_sync) jit_crash_sync(uc);

            // Reconstruct guest segfault_addr from registers
            uint64_t x7 = uc->uc_mcontext->__ss.__x[7];
            uint64_t x10 = uc->uc_mcontext->__ss.__x[10];
            uint64_t guest_addr = (x7 - x10) & 0xffffffffffffULL;

            jit_last_host_fault = (uint64_t)info->si_addr;
            jit_last_x7 = x7;
            jit_last_x10 = x10;
            jit_crash_count++;

            // Determine read/write from host ESR
            uint64_t esr = uc->uc_mcontext->__es.__esr;
            bool was_write = (esr & 0x40) != 0;

            // Write crash info directly to cpu_state. segfault_was_write is a
            // `bool`: store 1 byte (the gadgets use strb), not an int.
            *(uint64_t *)(cpu_ptr + CRASH_CPU_segfault_addr) = guest_addr;
            *(bool *)(cpu_ptr + CRASH_CPU_segfault_was_write) = was_write;
            *(uint64_t *)(cpu_ptr + CRASH_CPU_pc) = (uint64_t)jit_saved_pc;

            // Restore SP to the value saved by fiber_enter
            uc->uc_mcontext->__ss.__sp = exit_sp;

            // Redirect execution to crash trampoline
            uc->uc_mcontext->__ss.__pc = (uint64_t)jit_crash_trampoline;

            // Unblock signal so it can fire again
            sigset_t unblock;
            sigemptyset(&unblock);
            sigaddset(&unblock, sig);
            sigprocmask(SIG_UNBLOCK, &unblock, NULL);

            return;
        }
        char msg[160];
        int mlen = snprintf(msg, sizeof(msg),
            "\n=== iSH JIT recovery refused: exit_sp 0x%llx outside [sp 0x%llx, top 0x%llx] ===\n",
            (unsigned long long)exit_sp, (unsigned long long)cur_sp, (unsigned long long)stack_top);
        write(STDERR_FILENO, msg, mlen);
    }
not_recoverable: ;
#endif
    // Check if this is an iSH guest thread by testing the thread-local `in_jit` variable.
    // `in_jit` is only ever set on iSH execution threads. For non-iSH threads (e.g. Swift
    // async tasks, networking, UI), we must NOT intercept the signal — doing so kills the
    // thread via pthread_exit, which crashes the app (FOUNDATION 1 termination).
    // Instead, reset the signal to default and re-raise so the system crash reporter
    // handles it normally.
    //
    // Note: `in_jit` is 0 here (the in_jit==1 case was handled above). We use a separate
    // thread-local marker set when iSH threads start, to distinguish iSH threads with
    // in_jit==0 (between JIT runs) from non-iSH threads (never set).
    if (!ish_thread_marker) {
        jit_forward_non_ish_signal(sig, info, ctx);
        return;
    }

    // Non-JIT crash in an iSH guest thread.
    // Unlike upstream (standalone process where _exit is fine), we're embedded
    // in the app — _exit would kill the entire app. Instead, log diagnostics
    // and terminate only this guest thread.
    char buf[512];
    int len;
    ucontext_t *uc = (ucontext_t *)ctx;
    len = snprintf(buf, sizeof(buf), "\n=== iSH GUEST CRASH: signal %d ===\nfault addr: %p\n", sig, info->si_addr);
    write(STDERR_FILENO, buf, len);
#ifdef __aarch64__
    len = snprintf(buf, sizeof(buf),
        "pc:  0x%llx\nlr:  0x%llx\nsp:  0x%llx\n"
        "x0:  0x%llx\nx1:  0x%llx\nx2:  0x%llx\n"
        "x7:  0x%llx\nx28: 0x%llx\n",
        uc->uc_mcontext->__ss.__pc, uc->uc_mcontext->__ss.__lr,
        uc->uc_mcontext->__ss.__sp,
        uc->uc_mcontext->__ss.__x[0], uc->uc_mcontext->__ss.__x[1],
        uc->uc_mcontext->__ss.__x[2],
        uc->uc_mcontext->__ss.__x[7], uc->uc_mcontext->__ss.__x[28]);
    write(STDERR_FILENO, buf, len);
#endif
    void *bt[20];
    int n = backtrace(bt, 20);
    backtrace_symbols_fd(bt, n, STDERR_FILENO);

    // [T-ish-crash-park-pids-lock] This thread is about to sleep forever. If it
    // faulted inside a pids_lock critical section, parking it with the lock
    // held stops every later fork() in task_create_ - the whole guest freezes
    // while the app looks alive (2026-10-14: a leaked gh thread faulted in
    // poll_wait's idle check). Whatever it was doing under the lock is lost
    // either way; releasing it at least lets the rest of the guest run. Only
    // pids_lock is checked: it is the one lock every fork needs, and lock_t
    // records its owner. A last line of defence - the kernel fixes
    // (T-ish-leaked-thread-poll, T-ish-exit-valve-progress) remove the known
    // path into this.
    if (pthread_equal(pids_lock.owner, pthread_self())) {
        static const char released[] =
            "[iSH][CRASH-PARK] crashed thread held pids_lock; releasing it before parking\n";
        write(STDERR_FILENO, released, sizeof(released) - 1);
        unlock(&pids_lock);
    }

    // Block all signals and suspend this thread forever.
    // pthread_exit() triggers SIGTRAP on iOS in certain thread states.
    sigset_t all;
    sigfillset(&all);
    pthread_sigmask(SIG_BLOCK, &all, NULL);
    select(0, NULL, NULL, NULL, NULL);
    __builtin_unreachable();
}

/// Custom die handler for embedded iSH: logs the fatal message and terminates
/// only the current thread instead of calling abort() which kills the entire app.
// [T-ish-footprint-brake] Feed the kernel's memory governor the two numbers
// jetsam actually operates on: the app's physical footprint and its remaining
// allowance. `limit = phys_footprint + os_proc_available_memory()` is the live
// per-app jetsam line — both terms are cheap calls, so no hardcoded per-device
// table and no boot-time snapshot that goes stale (avail on this device has
// been observed to swing 2030 MB busy -> 3300+ MB idle).
//
// The kernel side (ish_set_memory_status) owns the state machine: BRAKE below
// 10% headroom, release above 15%, critical pressure forces it, and a feed
// older than 2s fails closed. This function just reports the truth on a 250ms
// timer plus on OS memory-pressure events. If it ever stops running, the
// staleness rule brakes the guest rather than letting it allocate blind.
static void ish_memory_governor_tick(bool pressureCritical) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    uint64_t footprint = 0;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS)
        footprint = info.phys_footprint;
    uint64_t avail = (uint64_t)ish_available_memory();
    if (footprint == 0 || avail == 0)
        return; // couldn't measure — the staleness rule handles a dead feed
    ish_set_memory_status(footprint + avail, avail, pressureCritical);
}

static void ish_memory_governor_start(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
        // 250ms cadence: guest dirtying is bounded by emulation speed
        // (~40 MB/s measured in the 2026-08-24 incident), so per-tick
        // overshoot is ~10 MB against a 10%-of-limit brake margin.
        static dispatch_source_t timer;
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        dispatch_source_set_timer(timer, DISPATCH_TIME_NOW,
                                  250 * NSEC_PER_MSEC, 50 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(timer, ^{ ish_memory_governor_tick(false); });
        dispatch_resume(timer);
        // OS pressure events arrive faster than any poll — treat CRITICAL as
        // an immediate brake regardless of our own arithmetic.
        static dispatch_source_t pressure;
        pressure = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE,
                                          0,
                                          DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
                                          q);
        dispatch_source_set_event_handler(pressure, ^{
            bool critical = (dispatch_source_get_data(pressure) & DISPATCH_MEMORYPRESSURE_CRITICAL) != 0;
            ish_memory_governor_tick(critical);
        });
        dispatch_resume(pressure);
    });
    // Synchronous first feed so footprint mode is active before the first
    // guest process ever runs — the ledger below stays as the fallback for
    // the (never-observed) case where both measurements return zero.
    ish_memory_governor_tick(false);
}

static void embedded_die_handler(const char *msg) {
    // Log to stderr (captured by LoggingManager)
    char buf[4096];
    int len = snprintf(buf, sizeof(buf), "\n=== iSH FATAL: %s ===\n", msg);
    write(STDERR_FILENO, buf, len);
    NSLog(@"ISHKernel: die() called: %s", msg);

    // Block all signals and suspend this thread forever.
    // pthread_exit() triggers SIGTRAP on iOS in certain thread states,
    // crashing the entire app. The iSH task thread is expendable — parking
    // it is safe and avoids taking down the process.
    sigset_t all;
    sigfillset(&all);
    pthread_sigmask(SIG_BLOCK, &all, NULL);
    select(0, NULL, NULL, NULL, NULL);  // sleep forever
    __builtin_unreachable();
}

// BEGIN JitAltstack
/// [T-crash-quickaction-tlv] A signal altstack in its own mapping with a
/// PROT_NONE guard page on each side. It used to be a 128 KB static array in
/// the app's __bss, between the TLV descriptors and Swift's once tokens /
/// metadata caches; anything running past either end of it (a handler or an
/// adopting runtime using more than it was given) silently overwrote those
/// words. Now an overrun faults at the guard page with its own address.
/// NULL when the mapping fails: no altstack, signals run on the thread stack.
static void *jit_altstack_alloc(size_t size) {
    size_t page = (size_t)getpagesize();
    size = (size + page - 1) & ~(page - 1);
    size_t total = size + 2 * page;
    char *base = mmap(NULL, total, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (base == MAP_FAILED) return NULL;
    if (mprotect(base, page, PROT_NONE) != 0 || mprotect(base + page + size, page, PROT_NONE) != 0) {
        munmap(base, total);
        return NULL;
    }
    return base + page;
}
// END JitAltstack

// BEGIN DataOnceWatch
/// [T-crash-bss-once-watch] 1.15 build 12 (iOS 27.0, 2026-10-07 14:26) died in
/// ContentView.body reading QuickActionWorkflow.shared.$state: the once token
/// said "initialised" but the static's storage word read 0, so the getter
/// loaded from nil + 0x28. Same family as the 2026-10-05 crash (a once token,
/// a metadata cache and a TLV thunk back to 0), but this word sat in __common,
/// 10 MB away from the two canaries above, which therefore never fired. The
/// writer is still unknown.
///
/// A completed dispatch_once / swift_once token settles to ~0 (libdispatch
/// first stores a generation and marks it ~0 on a later call once quiesced)
/// and then holds ~0 for the life of the process; there are hundreds of them
/// spread through the image's static data. Watch all of them: one that reads 0
/// again proves its page was wiped. The report names the zeroed words as image offsets (add the __TEXT
/// vmaddr, 0x100000000 for the app binary, to look them up with nm), whether
/// each page is now entirely zero, and its VM region now and at the first
/// scan - a page replaced by a new mapping (munmap + mmap) is backed by a
/// different VM object, one zeroed in place (memset) by the same one.
#include <dlfcn.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <time.h>

typedef void (*data_once_watch_log_fn)(const char *line);

#define DATA_ONCE_DONE UINT64_MAX
#define DATA_ONCE_MAX_REGIONS 64
#define DATA_ONCE_MAX_REPORTS 3
#define DATA_ONCE_MAX_PAGES_PER_REPORT 8

struct data_once_region {
    uint64_t start, size;
    uint32_t tag, share, object, prot;
};

struct data_once_watch {
    const struct mach_header_64 *image;
    uint64_t lo, hi;             // span of the watched sections in memory
    uint64_t *slots;             // addresses that held ~0 at the last scan
    size_t count, cap;
    uint64_t *preset;            // addresses that already held ~0 at image load
    size_t preset_count, preset_cap;
    struct data_once_region regions[DATA_ONCE_MAX_REGIONS];   // at the first scan
    size_t region_count;
    unsigned reports;
};

static const char *const k_data_once_sections[] = {"__data", "__bss", "__common"};

static bool data_once_region_at(uint64_t addr, struct data_once_region *out) {
    vm_address_t a = (vm_address_t)addr;
    vm_size_t size = 0;
    natural_t depth = 0;
    struct vm_region_submap_info_64 info;
    mach_msg_type_number_t n = VM_REGION_SUBMAP_INFO_COUNT_64;
    if (vm_region_recurse_64(mach_task_self(), &a, &size, &depth,
                             (vm_region_recurse_info_t)&info, &n) != KERN_SUCCESS)
        return false;
    *out = (struct data_once_region){a, size, info.user_tag, info.share_mode,
                                     info.object_id, (uint32_t)info.protection};
    return true;
}

static bool data_once_append(uint64_t **list, size_t *count, size_t *cap, uint64_t addr) {
    if (*count == *cap) {
        size_t grown_cap = *cap ? *cap * 2 : 1024;
        uint64_t *grown = realloc(*list, grown_cap * sizeof(uint64_t));
        if (grown == NULL) return false;
        *list = grown;
        *cap = grown_cap;
    }
    (*list)[(*count)++] = addr;
    return true;
}

/// True when `addr` held ~0 at image load. The list is ascending (sections
/// are walked in address order), so a binary search.
static bool data_once_is_preset(const struct data_once_watch *w, uint64_t addr) {
    size_t lo = 0, hi = w->preset_count;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (w->preset[mid] == addr) return true;
        if (w->preset[mid] < addr) lo = mid + 1; else hi = mid;
    }
    return false;
}

/// Points the watch at the image containing `anchor`, records the span of its
/// static data, and remembers every __data word that is ~0 before any code
/// has run: those are initialisers such as iSH's `static int cached = -1`
/// pairs (one merged 8-byte word reads ~0), which later legitimately become
/// 0. Once tokens start at 0, so none of them is excluded. Call at image load.
/// False when the image has none of the sections.
static bool data_once_init(struct data_once_watch *w, const void *anchor) {
    Dl_info info;
    if (dladdr(anchor, &info) == 0 || info.dli_fbase == NULL) return false;
    w->image = (const struct mach_header_64 *)info.dli_fbase;
    w->lo = UINT64_MAX;
    w->hi = 0;
    for (size_t s = 0; s < sizeof(k_data_once_sections) / sizeof(k_data_once_sections[0]); s++) {
        unsigned long size = 0;
        uint8_t *sect = getsectiondata(w->image, "__DATA", k_data_once_sections[s], &size);
        if (sect == NULL || size == 0) continue;
        if ((uint64_t)sect < w->lo) w->lo = (uint64_t)sect;
        if ((uint64_t)sect + size > w->hi) w->hi = (uint64_t)sect + size;
    }
    unsigned long size = 0;
    uint8_t *data = getsectiondata(w->image, "__DATA", "__data", &size);
    if (data != NULL) {
        uint64_t start = ((uint64_t)data + 7) & ~7ULL, end = (uint64_t)data + size;
        for (uint64_t a = start; a + sizeof(uint64_t) <= end; a += sizeof(uint64_t))
            if (*(volatile uint64_t *)a == DATA_ONCE_DONE
                && !data_once_append(&w->preset, &w->preset_count, &w->preset_cap, a))
                break;
    }
    return w->hi > w->lo;
}

/// Rebuilds the slot list from the words that hold ~0 now, and on the first
/// call records the VM regions over the span. Pages that are not resident are
/// skipped: reading one would fault a fresh zero page in for nothing (a page a
/// token was written to is resident, or compressed and then simply missed).
static void data_once_scan(struct data_once_watch *w) {
    w->count = 0;
    uint64_t page = (uint64_t)vm_page_size;
    for (size_t s = 0; s < sizeof(k_data_once_sections) / sizeof(k_data_once_sections[0]); s++) {
        unsigned long size = 0;
        uint8_t *sect = getsectiondata(w->image, "__DATA", k_data_once_sections[s], &size);
        if (sect == NULL || size < sizeof(uint64_t)) continue;
        uint64_t start = ((uint64_t)sect + 7) & ~7ULL, end = (uint64_t)sect + size;
        for (uint64_t p = start & ~(page - 1); p < end; p += page) {
            char resident = 0;
            if (mincore((void *)p, (size_t)page, &resident) != 0 || !(resident & MINCORE_INCORE))
                continue;
            uint64_t a = p < start ? start : p, e = p + page < end ? p + page : end;
            for (; a + sizeof(uint64_t) <= e; a += sizeof(uint64_t))
                if (*(volatile uint64_t *)a == DATA_ONCE_DONE && !data_once_is_preset(w, a)
                    && !data_once_append(&w->slots, &w->count, &w->cap, a))
                    return;
        }
    }
    if (w->region_count == 0) {
        for (uint64_t a = w->lo; a < w->hi && w->region_count < DATA_ONCE_MAX_REGIONS;) {
            struct data_once_region r;
            if (!data_once_region_at(a, &r) || r.size == 0) break;
            w->regions[w->region_count++] = r;
            a = r.start + r.size;
        }
    }
}

static const struct data_once_region *data_once_baseline(const struct data_once_watch *w, uint64_t addr) {
    for (size_t i = 0; i < w->region_count; i++)
        if (addr >= w->regions[i].start && addr < w->regions[i].start + w->regions[i].size)
            return &w->regions[i];
    return NULL;
}

static void data_once_describe(const struct data_once_watch *w, const struct data_once_region *r,
                               char *buf, size_t n) {
    if (r == NULL) {
        snprintf(buf, n, "unknown");
        return;
    }
    uint64_t base = (uint64_t)w->image;
    snprintf(buf, n, "[+0x%llx +0x%llx) prot=%u tag=%u share=%u obj=0x%x",
             (unsigned long long)(r->start - base), (unsigned long long)(r->start + r->size - base),
             r->prot, r->tag, r->share, r->object);
}

static bool data_once_page_is_zero(uint64_t page_start, uint64_t page) {
    for (uint64_t a = page_start; a < page_start + page; a += sizeof(uint64_t))
        if (*(volatile uint64_t *)a != 0) return false;
    return true;
}

/// Counts the watched words that read 0 now and logs them (at most
/// DATA_ONCE_MAX_REPORTS times per process, so a wipe is reported without
/// flooding the log). A word that moved from ~0 to another non-zero value is
/// not counted: that is a variable that happened to hold -1, not a wipe.
static size_t data_once_check(struct data_once_watch *w, double uptime, data_once_watch_log_fn log) {
    size_t zeroed = 0, first = 0, last = 0;
    for (size_t i = 0; i < w->count; i++) {
        if (*(volatile uint64_t *)w->slots[i] != 0) continue;
        if (zeroed++ == 0) first = i;
        last = i;
    }
    if (zeroed == 0 || w->reports >= DATA_ONCE_MAX_REPORTS) return zeroed;
    w->reports++;
    uint64_t base = (uint64_t)w->image, page = (uint64_t)vm_page_size;
    char line[640];
    snprintf(line, sizeof(line),
             "[BssCanary] ⚠️ %zu of %zu completed once tokens read 0 again at %.0fs since launch "
             "(image offsets +0x%llx..+0x%llx) - the app's static data was wiped; expect unrelated crashes "
             "(nil statics, re-run initialisers, zero TLV thunks)",
             zeroed, w->count, uptime,
             (unsigned long long)(w->slots[first] - base), (unsigned long long)(w->slots[last] - base));
    log(line);
    uint64_t prev_page = 0;
    unsigned pages = 0;
    for (size_t i = first; i <= last && pages < DATA_ONCE_MAX_PAGES_PER_REPORT; i++) {
        uint64_t pg = w->slots[i] & ~(page - 1);
        if (*(volatile uint64_t *)w->slots[i] != 0 || pg == prev_page) continue;
        prev_page = pg;
        pages++;
        size_t on_page = 0, zero_on_page = 0;
        for (size_t j = 0; j < w->count; j++) {
            if ((w->slots[j] & ~(page - 1)) != pg) continue;
            on_page++;
            if (*(volatile uint64_t *)w->slots[j] == 0) zero_on_page++;
        }
        struct data_once_region now;
        bool have_now = data_once_region_at(pg, &now) && now.start <= pg;
        const struct data_once_region *then = data_once_baseline(w, pg);
        // Compare the backing object, not the bounds: any later mapping change
        // inside the original region splits it, which moves the bounds of
        // untouched pages too.
        bool replaced = have_now && then != NULL
            && (now.object != then->object || now.tag != then->tag);
        char now_s[160], then_s[160];
        data_once_describe(w, have_now ? &now : NULL, now_s, sizeof(now_s));
        data_once_describe(w, then, then_s, sizeof(then_s));
        snprintf(line, sizeof(line),
                 "[BssCanary]   page +0x%llx: %zu/%zu tokens zeroed, page all zero=%s, region replaced=%s; "
                 "now %s; at first scan %s",
                 (unsigned long long)(pg - base), zero_on_page, on_page,
                 data_once_page_is_zero(pg, page) ? "yes" : "no",
                 then == NULL || !have_now ? "unknown" : (replaced ? "yes" : "no"), now_s, then_s);
        log(line);
    }
    return zeroed;
}

/// Checks every 5 s; every minute (and first at 20 s, after launch-time
/// initialisers ran) checks and then rescans, so tokens completed later are
/// watched too. All on one timer source, so ticks never overlap.
static void data_once_watch_start(const void *anchor, data_once_watch_log_fn log) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        static struct data_once_watch watch;
        if (!data_once_init(&watch, anchor)) return;
        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        __block unsigned ticks = 0;
        static dispatch_source_t timer;
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC),
                                  5 * NSEC_PER_SEC, NSEC_PER_SEC);
        dispatch_source_set_event_handler(timer, ^{
            double uptime = (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e9;
            if (ticks > 0) data_once_check(&watch, uptime, log);
            if (ticks % 12 == 0) {
                uint64_t s0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                data_once_scan(&watch);
                if (ticks == 0) {
                    char line[200];
                    snprintf(line, sizeof(line),
                             "[BssCanary] watching %zu once tokens over %.1f MB of static data "
                             "(%zu ~0 initialisers skipped, %zu regions, scan %.1f ms)",
                             watch.count, (double)(watch.hi - watch.lo) / 1048576.0,
                             watch.preset_count, watch.region_count,
                             (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - s0) / 1e6);
                    log(line);
                }
            }
            ticks++;
        });
        dispatch_resume(timer);
    });
}
// END DataOnceWatch

// [FEAT-261107-03] Canaries in this file's __data and __bss, next to iSH's statics.
MINIS_DIAG_CANARIES(ishkernel, 3, 4)
// [FEAT-261107-04] Read-only guard pages beside them: this file's statics open
// __data and __bss, so one page sits at the start of __data and one at the
// start of __bss, just above the TLV descriptors (__thread_vars).
MINIS_DIAG_GUARD_PAGE(data, "__DATA,__data")
MINIS_DIAG_GUARD_PAGE_BSS(bss)

static void data_once_watch_nslog(const char *line) {
    NSLog(@"ISHKernel: %s", line);
}

/// Runs at image load, before any of iSH starts: the 2026-10-07 crash gave no
/// sign of whether a guest had run, so the watch must not depend on it.
__attribute__((constructor))
static void data_once_watch_install(void) {
    data_once_watch_start((const void *)&data_once_watch_install, data_once_watch_nslog);
}

static double g_bss_canary_started_uptime;

/// [T-crash-quickaction-tlv] Logs once if a canary set at install has
/// changed - the app's own static data was overwritten. Cheap: four loads.
static void bss_canary_check(void) {
    // [FEAT-261107-03] The app-wide canaries and every TLV descriptor
    // (CrashSignalHandler.m DiagCore): logs only when what is damaged changed.
    NSString *canaries = minis_canary_check_report(0);
    if (canaries) NSLog(@"ISHKernel: [BssCanary] ⚠️ %@", canaries);
    // [FIX-261104-35] The TLV descriptors' thunks, which the earlier canaries
    // and DataOnceWatch do not cover, so the wipe gets a time in the log
    // instead of surfacing hours later as a PC 0 crash.
    static bool tlv_reported;
    if (!tlv_reported && !jit_handler_tlv_intact()) {
        tlv_reported = true;
        NSLog(@"ISHKernel: [BssCanary] ⚠️ __thread_vars TLV descriptor thunk(s) read 0 %.0fs after the canaries were set - "
              "the app's static data was overwritten; a later crash anywhere is likely (zero metadata caches, PC 0)",
              [[NSProcessInfo processInfo] systemUptime] - g_bss_canary_started_uptime);
    }
    static bool reported;
    if (reported) return;
    uint64_t b0 = g_bss_canary_before[0], b1 = g_bss_canary_before[1];
    uint64_t a0 = g_bss_canary_after[0], a1 = g_bss_canary_after[1];
    if (b0 == BSS_CANARY_PATTERN && b1 == BSS_CANARY_PATTERN
        && a0 == BSS_CANARY_PATTERN && a1 == BSS_CANARY_PATTERN) return;
    reported = true;
    NSLog(@"ISHKernel: [BssCanary] ⚠️ app __bss canary overwritten (before=%016llx,%016llx after=%016llx,%016llx) - "
          "static data near ISHKernel.m was clobbered; expect unrelated crashes (re-run once tokens, zero TLV thunks)",
          (unsigned long long)b0, (unsigned long long)b1, (unsigned long long)a0, (unsigned long long)a1);
}

static void bss_canary_start(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_bss_canary_started_uptime = [[NSProcessInfo processInfo] systemUptime];
        g_bss_canary_before[0] = g_bss_canary_before[1] = BSS_CANARY_PATTERN;
        g_bss_canary_after[0] = g_bss_canary_after[1] = BSS_CANARY_PATTERN;
        static dispatch_source_t timer;
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
                                  5 * NSEC_PER_SEC, NSEC_PER_SEC);
        dispatch_source_set_event_handler(timer, ^{ bss_canary_check(); });
        dispatch_resume(timer);
    });
}

static void install_jit_crash_handler(void) {
    // [T-crash-quickaction-tlv] Each thread that installs gets its OWN guarded
    // altstack (a static one was shared by every installing thread). Keep an
    // altstack this thread already has from an earlier boot.
    stack_t old;
    if (sigaltstack(NULL, &old) != 0 || (old.ss_flags & SS_DISABLE) || old.ss_sp == NULL) {
        void *altstack = jit_altstack_alloc(SIGSTKSZ);
        if (altstack != NULL) {
            stack_t ss = {.ss_sp = altstack, .ss_size = SIGSTKSZ};
            sigaltstack(&ss, NULL);
        } else {
            NSLog(@"ISHKernel: guarded signal altstack mmap failed - crash signals run on the thread stack");
        }
    }
    bss_canary_start();

    struct sigaction sa = {0};
    sa.sa_sigaction = jit_crash_handler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    // [T-crash-signal-refault] Keep what was installed before (the app's
    // CrashSignalHandler) for the non-iSH-thread path. A second boot must not
    // record our own handler as "previous", or that path would loop.
    const int crash_signals[] = { SIGSEGV, SIGBUS, SIGILL, SIGTRAP };
    for (size_t i = 0; i < sizeof(crash_signals) / sizeof(crash_signals[0]); i++) {
        int s = crash_signals[i];
        struct sigaction current;
        if (sigaction(s, NULL, &current) == 0
            && !((current.sa_flags & SA_SIGINFO) && current.sa_sigaction == jit_crash_handler)) {
            g_prev_crash_actions[s] = current;
        }
        sigaction(s, &sa, NULL);
    }
    // Note: SIGABRT intentionally NOT handled — it's used by the system
    // (assert(), Swift runtime, malloc failure) and intercepting it prevents
    // normal crash reporting and can mask OOM conditions.
    NSLog(@"ISHKernel: JIT crash recovery handler installed");
}

// Forward declaration of private methods for C callbacks
@interface ISHKernel()
- (void)handleCommandOutputInternal:(NSString *)output;
@end

#pragma mark - TTY Driver

// TTY write callback - sends output to UI
static int ish_tty_write(struct tty *tty, const void *buf, size_t len, bool blocking) {
    if (len == 0) return 0;

    NSData *data = [NSData dataWithBytes:buf length:len];
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];

    dispatch_async(dispatch_get_main_queue(), ^{
        // If we're waiting for command completion, buffer the output
        if (g_sharedKernel) {
            [g_sharedKernel handleCommandOutputInternal:text];
        }

        // Call output callback if set
        if (g_sharedKernel.outputCallback) {
            g_sharedKernel.outputCallback(data);
        } else {
            NSLog(@"ISHKernel: Warning - no output callback set");
        }

        // Also post notification
        [[NSNotificationCenter defaultCenter]
            postNotificationName:ISHTerminalOutputNotification
            object:nil
            userInfo:@{@"data": data}];
    });

    return (int)len;
}

static int ish_tty_init(struct tty *tty) {
    return 0;
}

static void ish_tty_cleanup(struct tty *tty) {
}

// Define TTY driver operations
static struct tty_driver_ops ish_console_ops = {
    .init = ish_tty_init,
    .write = ish_tty_write,
    .cleanup = ish_tty_cleanup,
};

// Define console TTY driver (used for init process stdio)
DEFINE_TTY_DRIVER(ish_console_driver, &ish_console_ops, TTY_CONSOLE_MAJOR, 8);

// PTY driver for interactive shell sessions (uses pty_open_fake)
static struct tty_driver ish_pty_driver = {.ops = &ish_console_ops};

#pragma mark - Process Exit Handler

static void handle_process_exit(struct task *task, int code) {
    // Only notify for init (parent == NULL) and direct children of init
    // (parent->parent == NULL). Grandchildren and deeper descendants are
    // ignored to avoid pids_lock contention with sys_wait4/wait_for.
    if (task->parent != NULL && task->parent->parent != NULL)
        return;

    pid_t pid = task->pid;
    dispatch_async(dispatch_get_main_queue(), ^{
#if TARGET_OS_OSX
        log_vm_engine_details_once();
#endif
        [[NSNotificationCenter defaultCenter]
            postNotificationName:ISHProcessExitedNotification
            object:nil
            userInfo:@{@"pid": @(pid), @"code": @(code)}];
    });
}

#pragma mark - ISHKernel Implementation

/// [FEAT-261027-15] An app thread lent to the iSH kernel for one scope:
/// `int x __attribute__((cleanup(diag_borrow_scope_end))) = diag_borrow_scope_begin();`
/// ends the span on every return.
static int diag_borrow_scope_begin(void) {
    minis_ish_diag_borrow_begin();
    return 0;
}
static void diag_borrow_scope_end(int *unused) {
    (void) unused;
    minis_ish_diag_borrow_end();
}

@implementation ISHKernel {
    BOOL _isBooted;
    struct tty *_consoleTTY;
    NSString *_rootPath;    // Host filesystem path to fakefs root (contains data/ + meta.db)
    NSString *_dataPath;    // Host filesystem path to fakefs data/ directory
    NSString *_dnsHostPath; // Host path to resolv.conf (Library/MinisChat/dns/resolv.conf)

    // Command execution state
    NSMutableString *_commandOutputBuffer;
    ISHCommandCompletionCallback _commandCompletionCallback;
    NSTimer *_commandTimeoutTimer;
    dispatch_queue_t _commandQueue;
}

#pragma mark - Diagnostics switch [FEAT-261107-03]

// BEGIN ShellRuntimeSwitch
/// [FEAT-261107-03] INV-261107-03 H2: is iSH the writer that wipes the app's
/// static data? An affected tester turns this on and runs as usual; if the
/// PC=0 / BoringSSL crashes stop, iSH is implicated. Off by default: an absent
/// key reads NO, and nothing else on the boot path changes.
static NSString *const ShellRuntimeDisabledDefaultsKey = @"diagDisableShellRuntime";
const int ISHKernelBootDisabledByDiagnostics = -95;   // -EOPNOTSUPP

+ (BOOL)isShellRuntimeDisabledForDiagnostics {
    static BOOL disabled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        disabled = [NSUserDefaults.standardUserDefaults boolForKey:ShellRuntimeDisabledDefaultsKey];
        if (disabled) NSLog(@"ISHKernel: [Diag] the shell runtime is off for this run (diagnostics switch)");
    });
    return disabled;
}
// END ShellRuntimeSwitch

#pragma mark - AOJIT [T-ios-aojit]

+ (BOOL)isAOJITEnabled {
    // [T-aojit-default-on] On unless the user switched it off: an absent key
    // (fresh install, or the setting never touched) reads YES, while a value
    // the user stored, on or off, is kept as is.
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults objectForKey:AOJITEnabledDefaultsKey] == nil) return YES;
    return [defaults boolForKey:AOJITEnabledDefaultsKey];
}

+ (void)setAOJITEnabled:(BOOL)enabled {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:AOJITEnabledDefaultsKey];
    [self applyAOJIT];
}

+ (void)applyAOJIT {
    BOOL on = [self isAOJITEnabled];
    const char *cmd = on ? "on" : "off";
    int rc = jit_control(cmd, strlen(cmd));
    NSLog(@"ISHKernel: [AOJIT] %s (rc=%d)", cmd, rc);
}

+ (NSString *)aojitStatusReport {
    size_t size = 16384;
    char *buf = malloc(size);
    if (buf == NULL) return @"";
    jit_describe(buf, size);
    NSString *text = [NSString stringWithUTF8String:buf] ?: @"";
    free(buf);
    return text;
}

+ (ISHKernel *)shared {
    static ISHKernel *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[ISHKernel alloc] init];
        g_sharedKernel = instance;
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _isBooted = NO;
        _consoleTTY = NULL;
        _commandOutputBuffer = [NSMutableString new];
        _commandQueue = dispatch_queue_create("com.minisapp.ish.command", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (BOOL)isBooted {
    return _isBooted;
}

- (int)bootWithRootPath:(NSString *)rootPath {
    if (_isBooted) {
        NSLog(@"ISHKernel: Already booted");
        return 0;
    }
    // [FEAT-261107-03] The diagnostics switch: nothing of iSH starts. The
    // callers check it first; this is the backstop.
    if ([ISHKernel isShellRuntimeDisabledForDiagnostics]) {
        NSLog(@"ISHKernel: [Diag] boot skipped - the shell runtime is off (diagnostics switch)");
        return ISHKernelBootDisabledByDiagnostics;
    }

    int err;

#if TARGET_OS_OSX
    // [FEAT-261027-17] Run guest code in the JIT instead of the
    // Hypervisor.framework VM, without a rebuild: launch with
    // `-ISHForceJIT YES` (or set the defaults key). libish reads ISH_HVF once,
    // at its first hvf_on(), which the boot below makes, so it must be set
    // here. An ISH_HVF already in the environment (an Xcode scheme) wins.
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"ISHForceJIT"] && getenv("ISH_HVF") == NULL) {
        setenv("ISH_HVF", "0", 1);
        NSLog(@"ISHKernel: ISHForceJIT set: guest code runs in the JIT");
    }
#endif

    // 0. Install JIT crash recovery handler (must be before any JIT code runs)
    install_jit_crash_handler();

    // [T-ish-anon-cap-dynamic] Derive the guest anonymous-memory cap from what
    // THIS device can actually spare, instead of one compile-time number that
    // is decorative on big phones and useless on small ones. os_proc_
    // available_memory() reports the current distance to the jetsam line;
    // give the guest a share of it (the app's own UI/WebViews/caches grow too)
    // and let the kernel-side setter clamp to the 2GB ceiling. Computed once
    // at boot — this runs foregrounded, which is the relevant budget: the
    // background line is far lower, but background guest CPU is already
    // throttled to ~5% duty so it cannot allocate fast enough to matter.
    //
    // ┌─────────────────────────────────────────────────────────────────────┐
    // │ [T-ish-anon-cap-share] GUEST_MEMORY_SHARE = 0.8 — DO NOT RAISE THIS │
    // │ without re-measuring low-memory devices first.                      │
    // └─────────────────────────────────────────────────────────────────────┘
    //
    // Raised 0.6 -> 0.8 deliberately (2026-08-25) to push the trip point out
    // for heavy guest workloads. This is a KNOWN, ACCEPTED TRADEOFF, not a
    // tuning knob: whatever share is NOT given to the guest is all the app
    // itself gets. Measured/estimated headroom left for the app at 0.8:
    //
    //   iPhone 17 Pro  available ~2030 MB -> guest ~1624 MB, app ~406 MB
    //   iPhone 11      available ~1400 MB -> guest ~1120 MB, app ~280 MB  (est.)
    //   iPhone 8       available ~700 MB  -> guest ~560 MB,  app ~140 MB  (est.)
    //
    // On an iPhone 8 the app alone has been observed at ~130 MB before the
    // guest allocates anything, so 0.8 leaves it almost nothing — one WebView
    // or a large transcript can push the APP over the jetsam line even while
    // the guest is dutifully under its cap. That is the failure this whole
    // mechanism exists to prevent, reappearing from the other side. Anything
    // above 0.8 should be considered broken on 2GB-class hardware unless the
    // iPhone 8/11 numbers above are replaced with real measurements.
    //
    // Note also that `avail` is DYNAMIC, not a fixed per-app quota: the same
    // iPhone 17 Pro reported 2030 MB while the system was busy (sys free
    // 1035/3851 MB) yet let the app reach 3363 MB on 2026-08-24 when it was
    // idle. So this cap moves with system pressure by design; the 2GB ceiling
    // in mm.h is what keeps a roomy moment from handing out an absurd limit.
    //
    // [T-ish-anon-cap-page-units] Divide by the HOST page size, not the guest
    // 4KB one. The counter is in guest pages, but each committed guest page
    // occupies a whole 16KB host page, so converting a host-byte budget with
    // 4096 authorises 4x what was intended — the 2026-08-25 device test
    // installed a nominal 1953MB cap that really allowed ~7.6GB, and the
    // runaway compile reached jetsam at 3361MB without one refusal firing.
    {
        size_t avail = ish_available_memory();
        size_t hostPage = (size_t)getpagesize();
        if (avail > 0 && hostPage > 0) {
            // See the GUEST_MEMORY_SHARE box above before changing this.
            static const double kGuestMemoryShare = 0.8;
            long pages = (long)((double)avail * kGuestMemoryShare / (double)hostPage);
            ish_set_anon_page_limit(pages);
            extern _Atomic long anon_page_limit;
            long effective = atomic_load(&anon_page_limit);
            // Report the HOST memory this authorises — the number that has to
            // stay under jetsam — not the guest-page count times 4KB.
            double capMB = (double)effective * (double)hostPage / (1024 * 1024);
            NSLog(@"ISHKernel: guest anon cap = %.0f MB host (%ld guest pages, "
                  @"host page %zuKB, share %.0f%%, app headroom %.0f MB, "
                  @"available %.0f MB, ceiling %.0f MB)",
                  capMB, effective, hostPage / 1024,
                  kGuestMemoryShare * 100.0,
                  (double)avail / (1024 * 1024) - capMB,
                  (double)avail / (1024 * 1024),
                  (double)ANON_MMAP_LIMIT_PAGES * (double)hostPage / (1024 * 1024));
        } else {
            NSLog(@"ISHKernel: os_proc_available_memory unavailable — keeping default anon cap");
        }
    }

    // [T-ish-footprint-brake] Start the live memory governor. Once its first
    // feed lands, the ledger cap installed above stops being the admission
    // control (it keeps counting for meminfo/diagnostics) and admission
    // follows real jetsam headroom instead — see mm.h for the design. The
    // ledger install stays because it is the fallback regime if the governor
    // can never measure (footprint mode never activates).
    ish_memory_governor_start();
    // [T-ish-cpu-top] Continuous per-thread CPU attribution in the daily log
    // (defined with the governor code further down).
    extern void ish_cpu_top_start(void);
    ish_cpu_top_start();
    // [T-ish-fork-rate] Thermal-driven fork-rate governor (defined next to [CPUTop]).
    extern void ish_fork_rate_governor_start(void);
    ish_fork_rate_governor_start();

    // Override die() to terminate only the iSH thread instead of abort()ing the app.
    extern void (*die_handler)(const char *msg);
    die_handler = embedded_die_handler;

    // 1. Mount root filesystem
    _rootPath = rootPath;
    _dataPath = [rootPath stringByAppendingPathComponent:@"data"];
    err = mount_root(&fakefs, _dataPath.fileSystemRepresentation);
    if (err < 0) {
        NSLog(@"ISHKernel: mount_root failed: %d", err);
        return err;
    }
    NSLog(@"ISHKernel: Root filesystem mounted at %@", _dataPath);

    // Register the rootfs's canonical (symlink-resolved) host path with
    // fakefs so fakefs_bind_mount_resolve_path can suppress
    // self-containing bind mounts. F_GETPATH on Apple platforms returns
    // the canonical path (e.g. /Users/<user>/Library/Containers/<bundle>
    // /Data/Documents/alpine-rootfs/data), so we must canonicalize via
    // realpath() — otherwise the ancestor check below misses on macOS
    // where the user's home tree happens to contain the sandbox.
    char canonical_data_path[PATH_MAX];
    if (realpath(_dataPath.fileSystemRepresentation, canonical_data_path) != NULL) {
        NSLog(@"ISHKernel: rootfs canonical data path = %s", canonical_data_path);
        fakefs_set_rootfs_data_path(canonical_data_path);
    } else {
        NSLog(@"ISHKernel: realpath(_dataPath) failed (errno=%d), bind-mount cycle guard disabled", errno);
    }

    // [T-ios-aojit] Before any guest code runs: the runtime starts with AOT
    // installs ON, and AOJIT must default to off.
    [ISHKernel applyAOJIT];

    // 2. Become init process (PID 1)
    err = become_first_process();
    if (err < 0) {
        NSLog(@"ISHKernel: become_first_process failed: %d", err);
        return err;
    }
    current->thread = pthread_self();
    NSLog(@"ISHKernel: Init process created (PID 1)");

    // 3. Create device nodes
    [self createDeviceNodes];

    // 3.5. Apply rootfs overlay patches (e.g. fetch-polyfill.js)
    FsApplyOverlay();

    // 4. Mount proc and devpts filesystems
    do_mount(&procfs, "proc", "/proc", "", 0);
    do_mount(&devptsfs, "devpts", "/dev/pts", "", 0);
    NSLog(@"ISHKernel: /proc and /dev/pts mounted");

    // 5. Bind-mount and configure DNS
    [self mountDnsConfig];

    // 6. Set exit hook
    exit_hook = handle_process_exit;

    // 6.1. [T-ish-netlink-stub-app-gate] Enable the AF_NETLINK stub.
    //
    // `ish_netlink_stub_enabled()` (fs/sock.c) reads `getenv("ISH_NETLINK_STUB")`
    // — the HOST process environment, not the guest shell's. On the CLI that is
    // set by the invoking command; inside the app nothing sets it, so the stub
    // stayed off and Go programs that probe the route table (tailscaled, and
    // anything using tsnet/netmon) failed with:
    //
    //     netmon.New: route ip+net: netlinkrib: address family not supported by protocol
    //
    // Exporting it from a guest `export` does NOT work: that writes the GUEST
    // environment, which `getenv` here never sees. It has to be set on the host
    // process, and it must happen before any guest process starts because the
    // gate caches its answer on first call.
    //
    // Overwrite flag 0: a value already present in the environment (a future
    // debug toggle, or a CLI-style launch) wins over this default.
    setenv("ISH_NETLINK_STUB", "1", 0);
    NSLog(@"ISHKernel: [Netlink] AF_NETLINK stub enabled (ISH_NETLINK_STUB=%s)",
          getenv("ISH_NETLINK_STUB") ?: "unset");

    // 6.2. Point guest AF_UNIX sockets at the app's sandboxed temp directory.
    // MUST run before any guest process starts (see setUpUnixSocketPrefix).
    [self setUpUnixSocketPrefix];

    // 6.5. Install the fork memory guard so guest process bursts can't drive
    // the app's footprint into the Jetsam limit (see minis_fork_memory_guard).
    // [T-ish-forkguard-stall] Compute the device-scaled ceiling and start the
    // pressure source BEFORE installing the guard, so the very first fork sees
    // real values rather than the conservative defaults.
    g_fork_guard_max_footprint = minis_fork_guard_compute_ceiling();
    minis_fork_guard_start_pressure_source();
    ish_set_fork_guard(minis_fork_memory_guard);
    NSLog(@"ISHKernel: [ForkGuard] installed — max footprint %.0fMB "
          @"(device RAM %.0fMB), waits only under system memory pressure, cap %ums",
          (double) g_fork_guard_max_footprint / (1024.0 * 1024.0),
          (double) [NSProcessInfo processInfo].physicalMemory / (1024.0 * 1024.0),
          MINIS_FORK_GUARD_MAX_WAIT_US / 1000);

    // 7. Register TTY driver and set up console device
    tty_drivers[TTY_CONSOLE_MAJOR] = &ish_console_driver;
    set_console_device(TTY_CONSOLE_MAJOR, 1);
    NSLog(@"ISHKernel: TTY driver registered, console device set");

    // 8. Create stdio for init process (stdin/stdout/stderr connected to console)
    err = create_stdio("/dev/console", TTY_CONSOLE_MAJOR, 1);
    if (err < 0) {
        NSLog(@"ISHKernel: create_stdio failed: %d (non-fatal)", err);
    } else {
        NSLog(@"ISHKernel: stdio created for init process");
    }

    // 9. Register native binary bindings (ffmpeg, etc.)
    ffmpeg_offload_register();
#if TARGET_OS_IOS
    clipboard_offload_register();
    healthkit_offload_register();
    alarm_offload_register();
    media_offload_register();
    device_offload_register();
    homekit_offload_register();
    player_offload_register();
    nfc_offload_register();
#else
    // macOS (PLATFORM_DIFFS M-1, M-28): HealthKit, HomeKit, NFC and AlarmKit
    // do not exist there; the clipboard, device, media and player offloads
    // need an AppKit port.
    noff_register_unavailable("apple-clipboard", "/usr/local/bin/apple-clipboard");
    noff_register_unavailable("apple-healthkit", "/usr/local/bin/apple-healthkit");
    noff_register_unavailable("apple-alarm", "/usr/local/bin/apple-alarm");
    noff_register_unavailable("apple-media", "/usr/local/bin/apple-media");
    noff_register_unavailable("apple-device", "/usr/local/bin/apple-device");
    noff_register_unavailable("apple-homekit", "/usr/local/bin/apple-homekit");
    noff_register_unavailable("apple-player", "/usr/local/bin/apple-player");
    noff_register_unavailable("apple-nfc", "/usr/local/bin/apple-nfc");
#endif
    calendar_offload_register();
    location_offload_register();
    weather_offload_register();
    vision_offload_register();
    open_offload_register();
    photos_offload_register();
    maps_offload_register();
    nlp_offload_register();
    speak_offload_register();
    speech_offload_register();
    notification_offload_register();
    model_use_offload_register();
    reminders_offload_register();
    bluetooth_offload_register();
    sessions_offload_register();
    scheduled_offload_register();
    browser_use_offload_register();
    config_offload_register();
    // [FEAT-261018-12] Bonjour / AWDL bridge (Network.framework) for guest programs.
    bonjour_offload_register();
    // Registered in every build: the `minis-debug logs` subcommand reads the
    // app's own runtime log in-process (OSLogStore + LoggingManager) and must
    // work on Release devices (T-ios-minis-debug-logs-oslogstore). The
    // RPC-backed subcommands inside the handler stay DEBUG-gated and
    // self-report as unavailable in Release.
    debug_offload_register();

    _isBooted = YES;
    NSLog(@"ISHKernel: Kernel initialized successfully");
#if TARGET_OS_OSX
    // [FEAT-261027-17] Which engine runs guest code, and why. Before this
    // the host log had no engine line at all. In the JIT, libish's text
    // ("engine: jit (no VM: ...)") is complete now; in the VM its first line
    // would claim 8-bit ASIDs, because the width is read from the first
    // vCPU, which no guest thread has yet - so only the engine here, and the
    // full text after the first command (log_vm_engine_details_once).
    if (ISHEngineIsVM()) {
        NSLog(@"ISHKernel: engine: vm (Hypervisor.framework); details after the first command");
    } else if (hvf_describe) {
        char engine[1024];
        hvf_describe(engine, sizeof engine);
        NSLog(@"ISHKernel: %s", engine);
    } else {
        NSLog(@"ISHKernel: engine: jit (this libish has no VM engine)");
    }
#endif

    return 0;
}

- (void)createDeviceNodes {
    // Create /dev directory structure
    generic_mkdirat(AT_PWD, "/dev", 0755);
    generic_mkdirat(AT_PWD, "/dev/pts", 0755);
#if TARGET_OS_OSX
    // [FEAT-261027-17] POSIX shared memory (shm_open, sem_open) lives in
    // /dev/shm, which the rootfs does not have: Python's multiprocessing
    // failed with FileNotFoundError under both engines. A plain directory, not
    // a tmpfs, so what a crashed program leaves there stays. The mode is set
    // again every boot (mkdirat leaves an existing one as it is).
    generic_mkdirat(AT_PWD, "/dev/shm", 01777);
    struct attr shm_mode = {.type = attr_mode, .mode = S_IFDIR | 01777};
    generic_setattrat(AT_PWD, "/dev/shm", shm_mode, true);
#endif

    // TTY devices
    generic_mknodat(AT_PWD, "/dev/tty1", S_IFCHR|0666, dev_make(TTY_CONSOLE_MAJOR, 1));
    generic_mknodat(AT_PWD, "/dev/tty2", S_IFCHR|0666, dev_make(TTY_CONSOLE_MAJOR, 2));
    generic_mknodat(AT_PWD, "/dev/tty3", S_IFCHR|0666, dev_make(TTY_CONSOLE_MAJOR, 3));
    generic_mknodat(AT_PWD, "/dev/tty4", S_IFCHR|0666, dev_make(TTY_CONSOLE_MAJOR, 4));
    generic_mknodat(AT_PWD, "/dev/tty5", S_IFCHR|0666, dev_make(TTY_CONSOLE_MAJOR, 5));
    generic_mknodat(AT_PWD, "/dev/tty6", S_IFCHR|0666, dev_make(TTY_CONSOLE_MAJOR, 6));
    generic_mknodat(AT_PWD, "/dev/tty7", S_IFCHR|0666, dev_make(TTY_CONSOLE_MAJOR, 7));
    generic_mknodat(AT_PWD, "/dev/tty", S_IFCHR|0666, dev_make(TTY_ALTERNATE_MAJOR, DEV_TTY_MINOR));
    generic_mknodat(AT_PWD, "/dev/console", S_IFCHR|0666, dev_make(TTY_ALTERNATE_MAJOR, DEV_CONSOLE_MINOR));
    generic_mknodat(AT_PWD, "/dev/ptmx", S_IFCHR|0666, dev_make(TTY_ALTERNATE_MAJOR, DEV_PTMX_MINOR));

    // Memory devices
    generic_mknodat(AT_PWD, "/dev/null", S_IFCHR|0666, dev_make(MEM_MAJOR, DEV_NULL_MINOR));
    generic_mknodat(AT_PWD, "/dev/zero", S_IFCHR|0666, dev_make(MEM_MAJOR, DEV_ZERO_MINOR));
    generic_mknodat(AT_PWD, "/dev/full", S_IFCHR|0666, dev_make(MEM_MAJOR, DEV_FULL_MINOR));
    generic_mknodat(AT_PWD, "/dev/random", S_IFCHR|0666, dev_make(MEM_MAJOR, DEV_RANDOM_MINOR));
    generic_mknodat(AT_PWD, "/dev/urandom", S_IFCHR|0666, dev_make(MEM_MAJOR, DEV_URANDOM_MINOR));

    NSLog(@"ISHKernel: Device nodes created");
}

- (void)refreshDns {
    if (!_dnsHostPath) {
        NSLog(@"ISHKernel: [DNS] Cannot refresh DNS — dnsHostPath not set yet");
        return;
    }
    NSLog(@"ISHKernel: [DNS] Refreshing DNS configuration");
    [self configureDns];
}

/// [T-ios-dns-config-serialized] One pass at a time. This is reached from
/// the network path monitor's queue, from the main thread (launch, rootfs
/// screen) and from the config registry, with nothing between them; the
/// resolver state below and the resolv.conf write then ran concurrently.
/// Crash reports 1.13(4) macOS, 1.15(11) and 1.16(1) iOS 27: SIGTRAP in
/// libsystem_notify under res_ninit, called from here on the monitor's
/// queue. The lock is not what fixed that: the cause was the res_nclose
/// below (now res_ndestroy) - see the comment there. Serializing stays
/// because the passes and the resolv.conf write did run concurrently.
- (void)configureDns {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    [lock lock];
    @try {
        [self configureDnsSerialized];
    } @finally {
        [lock unlock];
    }
}

/// Build resolv.conf content from iOS system resolver state.
- (void)configureDnsSerialized {
    // [T-ios-log-noise-reduction] This routine ran on every network change and
    // emitted ~10 NSLog lines each pass (~1.5k lines/day). Collapsed into a
    // single summary line at the end; the failure paths (res_ninit fail,
    // inet_ntop fail) still log individually since those are diagnostic.

    // [T-container-network-dns GH#396] DNS Mode = Custom: write exactly the
    // user's validated servers and stop — the system resolver is not consulted,
    // so a network change (which lands here via refreshDns) no longer replaces
    // them. nil = Auto, or Custom with no valid server saved: fall through to
    // the unchanged system-DNS path below.
    NSString *custom = [MinisContainerDns customResolvConfForKernel];
    if (custom) {
        NSLog(@"ISHKernel: [DNS] configured: mode=custom (user servers, system DNS ignored)");
        [self writeResolvConf:custom];
        return;
    }

    NSMutableString *resolvConf = [NSMutableString new];

    struct __res_state res;
    memset(&res, 0, sizeof(res));

    NSMutableArray<NSString *> *searchDomains = [NSMutableArray new];
    int serverCount = 0;
    int written = 0;
    BOOL initOk = (res_ninit(&res) == 0);

    if (initOk) {
        // Search domains
        for (int i = 0; i < MAXDNSRCH && res.dnsrch[i] != NULL; i++) {
            NSString *domain = [NSString stringWithUTF8String:res.dnsrch[i]];
            if (domain.length > 0) {
                [searchDomains addObject:domain];
            }
        }
        if (searchDomains.count > 0) {
            [resolvConf appendFormat:@"search %@\n", [searchDomains componentsJoinedByString:@" "]];
        }

        // Nameservers
        union res_sockaddr_union servers[NI_MAXSERV];
        serverCount = res_getservers(&res, servers, NI_MAXSERV);

        for (int i = 0; i < serverCount; i++) {
            if (servers[i].sin.sin_len == 0) {
                continue;
            }

            char addrStr[INET6_ADDRSTRLEN];
            const char *result = NULL;
            int family = servers[i].sin.sin_family;

            if (family == AF_INET) {
                result = inet_ntop(AF_INET, &servers[i].sin.sin_addr, addrStr, sizeof(addrStr));
            } else if (family == AF_INET6) {
                result = inet_ntop(AF_INET6, &servers[i].sin6.sin6_addr, addrStr, sizeof(addrStr));
            }

            if (result != NULL) {
                [resolvConf appendFormat:@"nameserver %s\n", addrStr];
                written++;
            } else {
                NSLog(@"ISHKernel: [DNS] server[%d] inet_ntop failed (family=%d, sin_len=%d)",
                      i, family, servers[i].sin.sin_len);
            }
        }

        // res_ndestroy, not res_nclose. Each res_ninit registers a
        // libnotify watch for the system DNS configuration
        // (notify_register_check from _dns_open_sys_config_notify), and only
        // res_ndestroy cancels it. With res_nclose the registrations pile
        // up once per network change until libnotify's per-process limit
        // traps (check_ipc_registration_limit, SIGTRAP) - about 9,500 calls
        // in a loop on macOS 27; res_ndestroy ran 200,000 without a trap.
        // res_ndestroy closes the sockets as well.
        res_ndestroy(&res);
    } else {
        NSLog(@"ISHKernel: [DNS] res_ninit failed — skipping system DNS");
    }

    // Fall back to public DNS if no system servers were found.
    BOOL usedFallback = NO;
    if ([resolvConf rangeOfString:@"nameserver"].location == NSNotFound) {
        usedFallback = YES;
        [resolvConf appendString:@"nameserver 8.8.8.8\n"];
        [resolvConf appendString:@"nameserver 8.8.4.4\n"];
    }

    NSLog(@"ISHKernel: [DNS] configured: search=%lu servers=%d/%d fallback=%@",
          (unsigned long)searchDomains.count, written, serverCount, usedFallback ? @"yes" : @"no");
    [self writeResolvConf:resolvConf];
}

/// Write resolv.conf to the host-side file that is bind-mounted into iSH.
/// Because /etc/resolv.conf is a file-level bind mount (symlink to the host
/// file), any write here is instantly visible to iSH processes — no VFS
/// or meta.db interaction needed.
- (void)writeResolvConf:(NSString *)content {
    NSData *data = [content dataUsingEncoding:NSUTF8StringEncoding];
    NSError *error = nil;

    BOOL ok = [data writeToFile:_dnsHostPath options:NSDataWritingAtomic error:&error];
    if (!ok) {
        NSLog(@"ISHKernel: [DNS] atomic write failed (%@) — retrying", error);
        error = nil;
        ok = [data writeToFile:_dnsHostPath options:0 error:&error];
    }

    if (ok) {
        NSLog(@"ISHKernel: [DNS] write OK — %lu bytes at %@", (unsigned long)data.length, _dnsHostPath);
    } else {
        NSLog(@"ISHKernel: [DNS] write FAILED — %@", error);
    }
}

/// [T-ios-ish-af-unix-sandbox GH#175] Point guest AF_UNIX sockets at the app's
/// own temp directory instead of the host's `/tmp`.
///
/// iSH does not implement Unix sockets in the guest — it translates each guest
/// address into a REAL host path `<sock_tmp_prefix><pid>.<socket_id>` and binds
/// that (`deps/ish/fs/sock.c:280`). The compiled-in default is `/tmp/ishsock`
/// (`fs/sock.c:229`), i.e. the iOS host `/tmp`, which no sandboxed app may
/// write. Every guest `bind()` therefore failed with EPERM: Terraform/OpenTofu
/// provider handshakes could never start (GH#175), and the minis-mcp-cli daemon
/// had to fall back to loopback TCP.
///
/// Upstream iSH fixed this in 2019 (`7704024a`) inside `app/AppDelegate.m`.
/// Minis does not compile that file — this class is its equivalent, and it
/// mirrors every other init from it (do_mount, DNS, exit_hook, tty_drivers,
/// create_stdio) EXCEPT this one line. So this is a re-alignment with upstream,
/// not a new mechanism, which is also why the fix belongs here rather than in
/// the cross-platform C core: `fs/sock.c` must not depend on Foundation, and
/// patching the fork there would conflict on the next upstream sync.
///
/// Notes for anyone touching this:
///   * `strdup` is load-bearing. `NSTemporaryDirectory()` returns an autoreleased
///     NSString; storing its `.UTF8String` in a global raw pointer would dangle
///     as soon as the pool drains.
///   * `NSTemporaryDirectory()` already ends in `/`, and `ishsock` is a FILENAME
///     PREFIX, not a directory — `sock.c` appends `<pid>.<id>` straight onto it.
///     Hence `stringByAppendingString:`, not `stringByAppendingPathComponent:`.
///   * Simulator is excluded, matching upstream: it is not sandboxed the same
///     way, and its container paths are longer (see the length check below).
///   * Must run BEFORE any guest process starts, since the prefix is read on
///     every bind. It is process-global and written once, so there is no
///     thread-safety or rootfs-reset concern: a reset re-runs boot, which
///     re-runs this, and the value does not depend on rootfs state.
- (void)setUpUnixSocketPrefix {
#if TARGET_OS_SIMULATOR
    // Upstream skips the simulator too — /tmp is writable there, and the
    // simulator's container path is long enough to risk the sun_path limit.
    NSLog(@"ISHKernel: [UnixSock] simulator — keeping default prefix '%s'", sock_tmp_prefix);
#else
    NSString *tempDir = NSTemporaryDirectory();

    // [GH#175] Drop the `/private` prefix if present. This is NOT cosmetic — it
    // is what makes the path fit at all. `NSTemporaryDirectory()` returns the
    // resolved form:
    //   /private/var/mobile/Containers/Data/Application/<uuid>/tmp/ishsock  = 96 bytes
    // and 96 + 12 (worst-case "<pid>.<id>") = 108 > 104, so the very first
    // device run of this fix hit the guard below and refused to install the
    // prefix. `/var` is a symlink to `/private/var`, so the short form names the
    // SAME directory:
    //   /var/mobile/Containers/Data/Application/<uuid>/tmp/ishsock           = 88 bytes
    // 88 + 12 = 100, which fits with 4 bytes to spare.
    if ([tempDir hasPrefix:@"/private/"]) {
        tempDir = [tempDir substringFromIndex:strlen("/private")];
    }

    NSString *prefix = [tempDir stringByAppendingString:@"ishsock"];

    // `struct sockaddr_un.sun_path` is only 104 bytes on Darwin, and
    // `sock.c`'s sprintf into it is UNCHECKED. The margin above is only 4
    // bytes, so if a future OS lengthens the container layout this must fail
    // loudly rather than smash the stack past the end of sun_path.
    const size_t kSunPathMax = sizeof(((struct sockaddr_un *)0)->sun_path);
    const size_t kSuffixWorstCase = 12; // "<pid>.<id>" + NUL
    if (prefix.UTF8String == NULL) {
        NSLog(@"ISHKernel: [UnixSock] ⚠️ temp dir unrepresentable — keeping default prefix");
        return;
    }
    size_t prefixLen = strlen(prefix.UTF8String);
    if (prefixLen + kSuffixWorstCase >= kSunPathMax) {
        NSLog(@"ISHKernel: [UnixSock] ⚠️ prefix too long for sun_path "
              @"(%zu + %zu >= %zu) — keeping default; guest AF_UNIX will fail",
              prefixLen, kSuffixWorstCase, kSunPathMax);
        return;
    }

    sock_tmp_prefix = strdup(prefix.UTF8String);
    NSLog(@"ISHKernel: [UnixSock] prefix → %s (%zu/%zu bytes of sun_path)",
          sock_tmp_prefix, prefixLen, kSunPathMax);
#endif
}

/// Set up /etc/resolv.conf as a file-level bind mount pointing to a host file.
/// Called once during boot, after the root filesystem and init process are ready.
/// The host file lives in Library/MinisChat/dns/resolv.conf and can be freely
/// updated by the app at any time — changes are instantly visible inside iSH.
- (void)mountDnsConfig {
    NSFileManager *fm = [NSFileManager defaultManager];

    // Determine host path: Library/MinisChat/dns/resolv.conf
    NSString *library = MinisLibraryDirectory();
    NSString *dnsDir = [library stringByAppendingPathComponent:@"MinisChat/dns"];
    _dnsHostPath = [dnsDir stringByAppendingPathComponent:@"resolv.conf"];

    // Ensure directory and seed file exist before bind mount
    if (![fm fileExistsAtPath:dnsDir]) {
        [fm createDirectoryAtPath:dnsDir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    if (![fm fileExistsAtPath:_dnsHostPath]) {
        // Seed with fallback DNS so the file is never empty
        [@"nameserver 8.8.8.8\nnameserver 8.8.4.4\n"
         writeToFile:_dnsHostPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        NSLog(@"ISHKernel: [DNS] seeded host resolv.conf at %@", _dnsHostPath);
    }

    // Bind mount: /etc/resolv.conf -> Library/MinisChat/dns/resolv.conf
    int err = fakefs_bind_mount("/etc/resolv.conf", _dnsHostPath.fileSystemRepresentation, false);
    if (err < 0) {
        NSLog(@"ISHKernel: [DNS] bind mount FAILED (%d) — writing via VFS fallback", err);
        // [T-container-network-dns] In Custom mode the seed below must be the
        // user's servers, not the public-DNS seed: that seed is exactly what a
        // Fake-IP / private-DNS user switched to Custom to avoid.
        NSString *customSeed = [MinisContainerDns customResolvConfForKernel];
        if (customSeed) {
            [customSeed writeToFile:_dnsHostPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        // Fallback: write directly through VFS like original iSH
        struct task *prev = current;
        int diagBorrow __attribute__((cleanup(diag_borrow_scope_end))) = diag_borrow_scope_begin();   // [FEAT-261027-15]
        (void) diagBorrow;
        current = pid_get_task(1);
        if (current) {
            NSString *seed = [NSString stringWithContentsOfFile:_dnsHostPath encoding:NSUTF8StringEncoding error:nil];
            if (seed) {
                struct fd *fd = generic_open("/etc/resolv.conf", O_WRONLY_ | O_CREAT_ | O_TRUNC_, 0666);
                if (!IS_ERR(fd)) {
                    fd->ops->write(fd, seed.UTF8String, [seed lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
                    fd_close(fd);
                    NSLog(@"ISHKernel: [DNS] VFS fallback write OK");
                }
            }
            current = prev;
        } else {
            current = prev;
        }
        // Keep _dnsHostPath set so refreshDns can still update the host file
        // (even though it won't auto-appear in iSH without the bind mount)
        return;
    }
    NSLog(@"ISHKernel: [DNS] bind mount OK: /etc/resolv.conf -> %@", _dnsHostPath);

    // Now populate with actual system DNS
    [self configureDns];
}

- (int)executeCommand:(NSArray<NSString *> *)command {
    if (command.count == 0) {
        NSLog(@"ISHKernel: Empty command");
        return -1;
    }

    if (!_isBooted) {
        NSLog(@"ISHKernel: Kernel not booted");
        return -1;
    }

    // Spawn shell as a child of init process
    // This must be done in a background thread
    NSArray<NSString *> *commandCopy = [command copy];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        // [FEAT-261027-15] This GCD worker runs kernel code (do_execve renames
        // it) until the block returns, on every path out of it.
        int diagBorrow __attribute__((cleanup(diag_borrow_scope_end))) = diag_borrow_scope_begin();
        (void) diagBorrow;
        // Create a new child process of init
        int err = become_new_init_child();
        if (err < 0) {
            NSLog(@"ISHKernel: become_new_init_child failed: %d", err);
            return;
        }

        // Create a pseudo-terminal (PTY) for the shell session.
        // This gives the shell a proper controlling terminal with job control,
        // unlike a console TTY which is shared with init and can't be acquired
        // as a controlling terminal by the child process.
        struct tty *tty = pty_open_fake(&ish_pty_driver);
        if (IS_ERR(tty)) {
            NSLog(@"ISHKernel: pty_open_fake failed: %ld", PTR_ERR(tty));
            return;
        }

        // Store TTY reference for input/resize (thread-safe: only read after this point)
        self->_consoleTTY = tty;

        // Set terminal window size
        struct winsize_ winsize = {.row = 24, .col = 200, .xpixel = 0, .ypixel = 0};
        tty_set_winsize(tty, winsize);
        NSLog(@"ISHKernel: PTY created (pts/%d), terminal size %dx%d", tty->num, winsize.col, winsize.row);

        // Connect stdio to the PTY slave device
        NSString *stdioFile = [NSString stringWithFormat:@"/dev/pts/%d", tty->num];
        err = create_stdio(stdioFile.fileSystemRepresentation, TTY_PSEUDO_SLAVE_MAJOR, tty->num);
        if (err < 0) {
            NSLog(@"ISHKernel: create_stdio failed: %d", err);
            return;
        }

        // Build argv. node gets NO V8 flags from here: the ish kernel adds the
        // right ones on every exec of node (its default mode, or the jitless
        // fallback when ISH_NODE_MODE=jitless). A --jitless / --no-expose-wasm
        // from the app would push node into that fallback, which halves the
        // node AOT image's hit rate and drops WebAssembly.
        char argv[16384];
        size_t pos = 0;
        int exec_argc = 0;

        const char *exec_path = commandCopy[0].UTF8String;
        const char *base = strrchr(exec_path, '/');
        base = base ? base + 1 : exec_path;
        bool is_node = (strcmp(base, "node") == 0);

        if (is_node) {
            // Copy argv[0] first
            size_t len = strlen(exec_path) + 1;
            memcpy(argv + pos, exec_path, len);
            pos += len;
            exec_argc++;
            // Copy remaining args (skip argv[0])
            for (NSUInteger ai = 1; ai < commandCopy.count; ai++) {
                const char *carg = commandCopy[ai].UTF8String;
                len = strlen(carg) + 1;
                if (pos + len >= sizeof(argv)) break;
                memcpy(argv + pos, carg, len);
                pos += len;
                exec_argc++;
            }
        } else {
            for (NSString *arg in commandCopy) {
                const char *carg = arg.UTF8String;
                size_t len = strlen(carg) + 1;
                if (pos + len >= sizeof(argv)) break;
                memcpy(argv + pos, carg, len);
                pos += len;
                exec_argc++;
            }
        }
        argv[pos] = '\0';

        // Build environment variables
        char envp_buf[8192];
        size_t envp_pos = 0;

#define KERNEL_ENVP_APPEND(s) do { \
    const char *_s = (s); \
    size_t _len = strlen(_s) + 1; \
    if (envp_pos + _len < sizeof(envp_buf) - 256) { \
        memcpy(envp_buf + envp_pos, _s, _len); \
        envp_pos += _len; \
    } \
} while(0)

        KERNEL_ENVP_APPEND("TERM=xterm-256color");
        KERNEL_ENVP_APPEND("HOME=/root");
        KERNEL_ENVP_APPEND("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/opt/bin:/usr/local/minis-custom/bin");
        KERNEL_ENVP_APPEND("LANG=C.UTF-8");
        KERNEL_ENVP_APPEND("CHARSET=UTF-8");
        KERNEL_ENVP_APPEND("ENV=/etc/profile");
        // Mirrors ISHShellExecutor: route browser-open calls to the in-app
        // preview shim. Needed for interactive terminal sessions too, where
        // Python's webbrowser module picks $BROWSER before $DISPLAY probing.
        KERNEL_ENVP_APPEND("BROWSER=/usr/local/bin/minis-open");
        // [T-ios-java-defaults] HotSpot default that suits the emulated guest: C1
        // only. Measured on vphone with OpenJDK 17 (2026-10-15): javac of 4 files
        // 17.3-19.3 s with the default tiered C2, 6.2-6.7 s with C1 only; an
        // integer loop 2.2-2.4 s vs 0.43 s - C2 itself is costly to run under
        // emulation (long FP-heavy loops can still do better on C2; pass
        // -XX:TieredStopAtLevel=4). No collector is preset: with C1 only, SerialGC
        // was no faster than G1 (javac 6.2-6.5 vs 6.4-6.7 s, startup ~0.2 s slower)
        // and a preset collector makes every command line that picks its own
        // (-XX:+UseG1GC, -XX:+UseParallelGC) fail with "Multiple garbage collectors
        // selected". JAVA_TOOL_OPTIONS (not JDK_JAVA_OPTIONS) so javac/jar/build
        // tools and JDK 8 get it too; the command line still wins, and the JVM
        // prints "Picked up JAVA_TOOL_OPTIONS: ..." on stderr when it applies.
        KERNEL_ENVP_APPEND("JAVA_TOOL_OPTIONS=-XX:TieredStopAtLevel=1");

        // Inject device timezone so iSH userspace sees local time.
        // Use POSIX TZ format with a fixed name to avoid abbreviations like "GMT+8"
        // which contain +/- and confuse musl's TZ parser.
        {
            NSTimeZone *tz = [NSTimeZone systemTimeZone];
            NSInteger secs = tz.secondsFromGMT;
            NSInteger hrs  = secs / 3600;
            NSInteger mins = labs(secs % 3600) / 60;
            NSString *posixTZ;
            if (mins != 0) {
                posixTZ = [NSString stringWithFormat:@"LCL%+ld:%02ld",
                           (long)-hrs, (long)mins];
            } else {
                posixTZ = [NSString stringWithFormat:@"LCL%+ld",
                           (long)-hrs];
            }
            NSString *tzEnv = [NSString stringWithFormat:@"TZ=%@", posixTZ];
            KERNEL_ENVP_APPEND(tzEnv.UTF8String);
        }

        // Inject runtime compatibility env vars (matches xX_main_Xx.h / kernel/exec.c)
#if TARGET_OS_OSX
        // [FEAT-261027-17] In the Hypervisor.framework VM guest code runs
        // natively and libish leaves GOMAXPROCS, PYTHONMALLOC and node's
        // zero_free.so out (kernel/exec.c); it only adds what is unset, so
        // setting them here would override that. Same test as libish's.
        const bool vm = ISHEngineIsVM();
#else
        const bool vm = false;
#endif
        KERNEL_ENVP_APPEND("GODEBUG=asyncpreemptoff=1");
        if (!vm) KERNEL_ENVP_APPEND("GOMAXPROCS=2");
        KERNEL_ENVP_APPEND("NO_COLOR=1");
        if (!vm) KERNEL_ENVP_APPEND("PYTHONMALLOC=malloc");
        KERNEL_ENVP_APPEND("PYTHONDONTWRITEBYTECODE=1");

        // Node-specific: LD_PRELOAD for zero_free.so
        if (is_node && !vm) {
            KERNEL_ENVP_APPEND("LD_PRELOAD=/lib/zero_free.so");
        }

        // Append custom environment variables
        NSDictionary<NSString *, NSString *> *customEnv = self->_customEnvironment;
        if (customEnv) {
            for (NSString *key in customEnv) {
                NSString *entry = [NSString stringWithFormat:@"%@=%@", key, customEnv[key]];
                KERNEL_ENVP_APPEND(entry.UTF8String);
            }
        }
        envp_buf[envp_pos] = '\0'; // double-NUL terminate

#undef KERNEL_ENVP_APPEND

        const char *envp = envp_buf;

        // Execute command
        err = do_execve(exec_path, exec_argc, argv, envp);
        if (err < 0) {
            NSLog(@"ISHKernel: do_execve failed: %d", err);
            return;
        }

        NSLog(@"ISHKernel: Starting shell process (PID %d)", current->pid);

        // Start task - this runs the emulator loop and doesn't return
        task_start(current);
    });

    NSLog(@"ISHKernel: Shell launch initiated: %@", command[0]);
    return 0;
}

- (void)sendInput:(NSData *)data {
    if (_consoleTTY && data.length > 0) {
        tty_input(_consoleTTY, data.bytes, data.length, false);
    }
}


- (void)sendInputString:(NSString *)input {
    NSData *data = [input dataUsingEncoding:NSUTF8StringEncoding];
    [self sendInput:data];
}

- (int)killConsoleSession {
    struct tty *tty = _consoleTTY;
    if (tty == NULL) return 0;
    lock(&tty->lock);
    pid_t_ sid = tty->session;
    unlock(&tty->lock);
    if (sid <= 0) return 0;
    int count = 0;
    // pids_lock guards the session list, as in send_group_signal.
    lock(&pids_lock);
    struct pid *pid = pid_get(sid);
    if (pid != NULL) {
        struct tgroup *group;
        list_for_each_entry(&pid->session, group, session) {
            send_signal(group->leader, SIGKILL_, SIGINFO_NIL);
            count++;
        }
    }
    unlock(&pids_lock);
    NSLog(@"ISHKernel: killConsoleSession sid=%d signalled=%d", sid, count);
    return count;
}

- (void)setTerminalSize:(int)columns rows:(int)rows {
    if (_consoleTTY) {
        struct winsize_ winsize;
        winsize.row = rows;
        winsize.col = columns;
        winsize.xpixel = 0;
        winsize.ypixel = 0;
        tty_set_winsize(_consoleTTY, winsize);
        NSLog(@"ISHKernel: Terminal size updated to %dx%d", columns, rows);
    } else {
        NSLog(@"ISHKernel: Warning - cannot set terminal size, TTY not initialized");
    }
}

- (int)bindMountPath:(NSString *)linuxPath toHostPath:(NSString *)hostPath {
    return [self bindMountPath:linuxPath toHostPath:hostPath readOnly:NO];
}

- (int)bindMountPath:(NSString *)linuxPath toHostPath:(NSString *)hostPath readOnly:(BOOL)readOnly {
    if (!_isBooted) {
        NSLog(@"ISHKernel: bindMount failed — kernel not booted");
        return -1;
    }
    int err = fakefs_bind_mount(linuxPath.fileSystemRepresentation,
                                hostPath.fileSystemRepresentation,
                                readOnly ? true : false);
    if (err < 0) {
        NSLog(@"ISHKernel: bindMount %@ -> %@ (ro=%d) failed: %d",
              linuxPath, hostPath, readOnly, err);
    }
    return err;
}

- (int)bindUnmountPath:(NSString *)linuxPath {
    if (!_isBooted) {
        return -1;
    }
    return fakefs_bind_unmount(linuxPath.fileSystemRepresentation);
}

#pragma mark - Command Execution with Completion

- (void)executeCommandAndWait:(NSString *)commandString
                      timeout:(NSTimeInterval)timeout
                   completion:(ISHCommandCompletionCallback)completion {
    if (!_isBooted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSError *error = [NSError errorWithDomain:@"ISHKernel"
                                                 code:-1
                                             userInfo:@{NSLocalizedDescriptionKey: @"Kernel not booted"}];
            completion(nil, error);
        });
        return;
    }

    if (_commandCompletionCallback) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSError *error = [NSError errorWithDomain:@"ISHKernel"
                                                 code:-2
                                             userInfo:@{NSLocalizedDescriptionKey: @"Another command is already executing"}];
            completion(nil, error);
        });
        return;
    }

    dispatch_async(_commandQueue, ^{
        // Clear buffer and set callback
        [self->_commandOutputBuffer setString:@""];
        self->_commandCompletionCallback = completion;

        // Set timeout if specified
        if (timeout > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_commandTimeoutTimer = [NSTimer scheduledTimerWithTimeInterval:timeout
                                                                              repeats:NO
                                                                                block:^(NSTimer *timer) {
                    [self completeCommandWithOutput:nil
                                              error:[NSError errorWithDomain:@"ISHKernel"
                                                                        code:-3
                                                                    userInfo:@{NSLocalizedDescriptionKey: @"Command timed out"}]];
                }];
            });
        }

        // Send command with newline
        NSString *commandWithNewline = [commandString stringByAppendingString:@"\n"];
        [self sendInputString:commandWithNewline];

        NSLog(@"ISHKernel: Executing command and waiting: %@", commandString);
    });
}

- (void)handleCommandOutputInternal:(NSString *)output {
    if (!_commandCompletionCallback) {
        return;
    }

    // Append to buffer
    [_commandOutputBuffer appendString:output];

    // Check if we've received a shell prompt (indicating command completion)
    // Common prompt patterns: "$ ", "# ", "root@minis:", etc.
    NSString *buffer = _commandOutputBuffer;

    // Look for prompt patterns at the end of the buffer
    // We look for patterns like:
    // - "$ " or "# " at the end
    // - "username@hostname:path$ " or similar
    // - Any line ending with "$ " or "# "
    NSArray<NSString *> *promptPatterns = @[
        @"\\$\\s*$",           // $ at end with optional whitespace
        @"#\\s*$",             // # at end with optional whitespace
        @"[a-zA-Z0-9_-]+@[a-zA-Z0-9_-]+:[^$#]*[$#]\\s*$",  // user@host:path$ or #
        @"\\[.*\\][$#]\\s*$"   // [some context]$ or #
    ];

    for (NSString *pattern in promptPatterns) {
        NSError *error = nil;
        NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern
                                                                               options:NSRegularExpressionAnchorsMatchLines
                                                                                 error:&error];
        if (regex) {
            NSRange range = NSMakeRange(0, buffer.length);
            NSTextCheckingResult *match = [regex firstMatchInString:buffer options:0 range:range];

            if (match) {
                // Found a prompt - command is complete
                NSLog(@"ISHKernel: Detected command completion (prompt pattern: %@)", pattern);

                // Extract the output (everything before the prompt)
                NSString *commandOutput = buffer;
                if (match.range.location > 0) {
                    commandOutput = [buffer substringToIndex:match.range.location];
                }

                // Clean up the output:
                // 1. Remove the echoed command line (first line)
                // 2. Remove trailing whitespace
                NSArray<NSString *> *lines = [commandOutput componentsSeparatedByString:@"\n"];
                if (lines.count > 1) {
                    // Skip first line (echoed command) and last empty lines
                    NSMutableArray<NSString *> *outputLines = [NSMutableArray array];
                    for (NSInteger i = 1; i < lines.count; i++) {
                        NSString *line = lines[i];
                        if (line.length > 0 || i < lines.count - 1) {
                            [outputLines addObject:line];
                        }
                    }
                    commandOutput = [outputLines componentsJoinedByString:@"\n"];
                }
                commandOutput = [commandOutput stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

                [self completeCommandWithOutput:commandOutput error:nil];
                return;
            }
        }
    }

    // If buffer is getting too large without a prompt, something might be wrong
    if (buffer.length > 100000) {
        NSLog(@"ISHKernel: Warning - command output buffer exceeded 100KB without prompt detection");
        [self completeCommandWithOutput:buffer
                                  error:[NSError errorWithDomain:@"ISHKernel"
                                                            code:-4
                                                        userInfo:@{NSLocalizedDescriptionKey: @"Output too large without prompt"}]];
    }
}

- (void)completeCommandWithOutput:(NSString *)output error:(NSError *)error {
    if (!_commandCompletionCallback) {
        return;
    }

    ISHCommandCompletionCallback callback = _commandCompletionCallback;
    _commandCompletionCallback = nil;

    // Cancel timeout timer
    if (_commandTimeoutTimer) {
        [_commandTimeoutTimer invalidate];
        _commandTimeoutTimer = nil;
    }

    // Call completion on main queue
    dispatch_async(dispatch_get_main_queue(), ^{
        callback(output, error);
    });

    NSLog(@"ISHKernel: Command completed with %@ (output: %ld chars)",
          error ? @"error" : @"success",
          (long)output.length);
}

@end

#pragma mark - Fakefs change tracker bridge

@implementation ISHFakefsChangeEvent {
    NSString *_linuxPath;
    int _op;
    int64_t _timestampNs;
    uint64_t _fsContext;
}
- (instancetype)initWithLinuxPath:(NSString *)linuxPath
                               op:(int)op
                      timestampNs:(int64_t)ts
                        fsContext:(uint64_t)ctx {
    if ((self = [super init])) {
        _linuxPath = [linuxPath copy];
        _op = op;
        _timestampNs = ts;
        _fsContext = ctx;
    }
    return self;
}
- (NSString *)linuxPath { return _linuxPath; }
- (int)op { return _op; }
- (int64_t)timestampNs { return _timestampNs; }
- (uint64_t)fsContext { return _fsContext; }
@end

@implementation ISHKernel (FakefsChange)

- (void)installFakefsChangeHandler:(void (^)(NSArray<ISHFakefsChangeEvent *> *))handler {
    if (handler == nil) {
        // Detach by installing a no-op handler — fakefs C layer treats nil
        // as "ignore call", so we install an empty block to clear behavior.
        fakefs_install_change_consumer(^(const struct fakefs_change_event *batch, int count) {
            (void)batch; (void)count;
        });
        return;
    }
    void (^handlerCopy)(NSArray<ISHFakefsChangeEvent *> *) = [handler copy];
    fakefs_install_change_consumer(^(const struct fakefs_change_event *batch, int count) {
        if (count <= 0) return;
        NSMutableArray<ISHFakefsChangeEvent *> *events = [NSMutableArray arrayWithCapacity:(NSUInteger)count];
        for (int i = 0; i < count; i++) {
            NSString *path = [NSString stringWithUTF8String:batch[i].linux_path];
            if (path == nil) continue;
            ISHFakefsChangeEvent *evt = [[ISHFakefsChangeEvent alloc]
                initWithLinuxPath:path
                               op:batch[i].op
                      timestampNs:batch[i].timestamp_ns
                        fsContext:batch[i].fs_context];
            [events addObject:evt];
        }
        handlerCopy(events);
    });
}

- (uint64_t)fakefsChangeDroppedCount {
    return fakefs_change_dropped_count();
}

@end

#pragma mark - Path translate hook bridge

/* Block storage for the registered ISHPathTranslateHandler. Atomically swapped
 * on install; the C trampoline below reads it on every hot-path translation. */
static _Atomic(void *) g_path_translate_block = NULL;

static bool ish_path_translate_trampoline(const char *guest_path,
                                          uint64_t fs_context,
                                          char *out_host_path,
                                          size_t out_size) {
    void *raw = atomic_load_explicit(&g_path_translate_block, memory_order_acquire);
    if (raw == NULL || guest_path == NULL || out_host_path == NULL || out_size == 0)
        return false;
    /* No retain/release dance: installPathTranslateHandler: never releases
     * a previously-installed block (see comment there), so this pointer
     * is guaranteed to outlive the trampoline call. */
    ISHPathTranslateHandler handler = (__bridge ISHPathTranslateHandler)raw;
    bool ok = false;
    @autoreleasepool {
        NSString *guest = [NSString stringWithUTF8String:guest_path];
        if (guest != nil) {
            NSString *host = handler(guest, fs_context);
            if (host != nil) {
                const char *cstr = host.fileSystemRepresentation;
                if (cstr != NULL) {
                    size_t len = strlen(cstr);
                    if (len + 1 <= out_size) {
                        memcpy(out_host_path, cstr, len + 1);
                        ok = true;
                    }
                }
            }
        }
    }
    return ok;
}

#pragma mark - Reverse path translate bridge

static _Atomic(void *) g_path_reverse_block = NULL;

static bool ish_path_reverse_trampoline(const char *host_path,
                                        char *out_guest_path,
                                        size_t out_size) {
    void *raw = atomic_load_explicit(&g_path_reverse_block, memory_order_acquire);
    if (raw == NULL || host_path == NULL || out_guest_path == NULL || out_size == 0)
        return false;
    ISHPathReverseHandler handler = (__bridge ISHPathReverseHandler)raw;
    bool ok = false;
    @autoreleasepool {
        NSString *host = [NSString stringWithUTF8String:host_path];
        if (host != nil) {
            NSString *guest = handler(host);
            if (guest != nil) {
                const char *cstr = [guest cStringUsingEncoding:NSUTF8StringEncoding];
                if (cstr != NULL) {
                    size_t len = strlen(cstr);
                    if (len + 1 <= out_size) {
                        memcpy(out_guest_path, cstr, len + 1);
                        ok = true;
                    }
                }
            }
        }
    }
    return ok;
}

#pragma mark - CPU Throttle (C-only hot path, no ObjC messaging)

// sleep_ratio = (1 - dutyCycle) / dutyCycle.  0 = disabled (foreground).
// Stored as fixed-point Q16: ratio_q16 = (int)(sleep_ratio * 65536).
static _Atomic int g_throttle_ratio_q16 = 0;
static _Atomic uint64_t g_throttle_tick_total = 0;
static _Atomic uint64_t g_throttle_sleep_total = 0;
static _Atomic uint64_t g_throttle_sleep_ns_total = 0;
static _Atomic uint64_t g_throttle_elapsed_ns_total = 0;
static _Atomic uint64_t g_throttle_last_log_ts = 0;

#define THROTTLE_LOG_INTERVAL_NS (60ULL * 1000000000ULL)
#define THROTTLE_DEBT_CLAMP_NS   (2000ULL * 1000000ULL) // was 100ms: debts above the old clamp were silently forgiven; 2s allows real braking at poke cadence
// [T-ish-throttle-deepred] Deep-brake clamp: with duty ≤5% the 2s clamp is
// not enough when the poke timer itself degrades. RED braking assumes a
// 100ms work quantum between pokes; if the governor's utility-QoS timer is
// delayed (thermal pressure, scheduler starvation) the quantum grows and
// per-thread duty rises with it — 500ms quanta against 2s sleeps is 20%
// duty, and N hot threads multiply that into kill territory. A 10s clamp
// keeps even a degraded 500ms quantum at ~4.8% duty. Foreground-return and
// signal latency stay bounded by the 100ms slice checks below.
#define THROTTLE_DEEP_CLAMP_NS   (10000ULL * 1000000ULL)
#define THROTTLE_DEEP_RATIO_Q16  ((int)((0.95 / 0.05) * 65536))  // duty ≤ 5%
#define THROTTLE_EAGER_DEBT_NS   (20ULL * 1000000ULL)   // pay every tick once debt passes this (bursts must not run 10 ticks ahead)

static int ish_throttle_trampoline(void) {
    int ratio = atomic_load_explicit(&g_throttle_ratio_q16, memory_order_relaxed);
    if (ratio <= 0) return 0;

    atomic_fetch_add_explicit(&g_throttle_tick_total, 1, memory_order_relaxed);

    static __thread uint64_t last_ts = 0;
    static __thread uint64_t owed_ns = 0;
    static __thread unsigned tick_count = 0;
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);

    if (last_ts == 0) {
        // [T-ish-throttle-coldstart] First tick of a NEW thread while
        // throttling is active. Previously this tick only set the baseline,
        // so a thread forked in the RED zone got a full-speed head start
        // until its second tick — and a fan-out of fresh workers could
        // overshoot the window faster than the governor's next sample could
        // react. Seed a starting debt instead: the recent global average
        // sleep quantum (what peer threads currently pay per cycle), or —
        // with no history yet — one 10ms timer quantum's worth of debt at
        // the current ratio. Deliberately coarse: this closes the loophole,
        // it does not model the thread's actual usage.
        last_ts = now;
        uint64_t sleeps = atomic_load_explicit(&g_throttle_sleep_total, memory_order_relaxed);
        uint64_t slept  = atomic_load_explicit(&g_throttle_sleep_ns_total, memory_order_relaxed);
        uint64_t seed = sleeps > 0 ? slept / sleeps
                                   : ((10000000ULL * (uint64_t)ratio) >> 16);
        if (seed > THROTTLE_DEBT_CLAMP_NS) seed = THROTTLE_DEBT_CLAMP_NS;
        owed_ns = seed;
        tick_count = 0;
    } else {
        uint64_t elapsed = now - last_ts;
        last_ts = now;

        // A long gap means the thread was blocked/descheduled, not burning
        // CPU — it owes nothing for time it did not run.
        if (elapsed > 500000000ULL) { tick_count = 0; owed_ns = 0; return 0; }

        atomic_fetch_add_explicit(&g_throttle_elapsed_ns_total, elapsed, memory_order_relaxed);

        // Accumulate sleep debt: owed += elapsed * ratio / 65536
        owed_ns += (elapsed * (uint64_t)ratio) >> 16;
    }

    // Pay every 10 ticks normally, or immediately once the debt passes the
    // eager threshold.
    if (owed_ns < THROTTLE_EAGER_DEBT_NS && ++tick_count < 10) return 0;
    tick_count = 0;
    if (owed_ns == 0) return 0;

    uint64_t clamp = ratio >= THROTTLE_DEEP_RATIO_Q16 ? THROTTLE_DEEP_CLAMP_NS
                                                      : THROTTLE_DEBT_CLAMP_NS;
    if (owed_ns > clamp) owed_ns = clamp;

    atomic_fetch_add_explicit(&g_throttle_sleep_total, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_throttle_sleep_ns_total, owed_ns, memory_order_relaxed);

    // Periodic log every 10s (only one thread wins the CAS)
    uint64_t last_log = atomic_load_explicit(&g_throttle_last_log_ts, memory_order_relaxed);
    if (now - last_log >= THROTTLE_LOG_INTERVAL_NS) {
        if (atomic_compare_exchange_weak_explicit(&g_throttle_last_log_ts, &last_log, now,
                                                   memory_order_relaxed, memory_order_relaxed)) {
            uint64_t ticks = atomic_load_explicit(&g_throttle_tick_total, memory_order_relaxed);
            uint64_t sleeps = atomic_load_explicit(&g_throttle_sleep_total, memory_order_relaxed);
            uint64_t slept_ns = atomic_load_explicit(&g_throttle_sleep_ns_total, memory_order_relaxed);
            uint64_t worked_ns = atomic_load_explicit(&g_throttle_elapsed_ns_total, memory_order_relaxed);
            uint64_t avg_tick_us = ticks > 0 ? (worked_ns / ticks / 1000) : 0;
            uint64_t avg_sleep_us = sleeps > 0 ? (slept_ns / sleeps / 1000) : 0;
            double actual_duty = (worked_ns + slept_ns) > 0
                ? (double)worked_ns / (double)(worked_ns + slept_ns) * 100.0
                : 0.0;
            NSLog(@"ISHKernel: [Throttle] ticks=%llu sleeps=%llu avgTick=%lluµs avgSleep=%lluµs duty=%.0f%%",
                  ticks, sleeps, avg_tick_us, avg_sleep_us, actual_duty);
        }
    }

    // Pay in 100ms slices, re-checking BETWEEN slices so neither of these is
    // ever blocked longer than one slice:
    //  - foreground return (ratio → 0),
    //  - signal delivery: receive_signals() runs only after this hook
    //    returns, so a pending SIGKILL/SIGTERM would otherwise wait out the
    //    full clamped sleep (up to 10s in deep RED) — that would visibly
    //    slow guest process kills and killProcessGroup's TERM→wait→KILL
    //    escalation. current->pending is read unlocked as a hint; a racy
    //    read only means one extra slice of latency.
    uint64_t remaining = owed_ns;
    while (remaining > 0) {
        if (atomic_load_explicit(&g_throttle_ratio_q16, memory_order_relaxed) <= 0)
            break;
        if (current != NULL && current->pending != 0)
            break;
        uint64_t slice = remaining > 100000000ULL ? 100000000ULL : remaining;
        struct timespec ts = { .tv_sec = 0, .tv_nsec = (long)slice };
        nanosleep(&ts, NULL);
        remaining -= slice;
    }
    owed_ns = 0;
    // [T-ish-throttle-sleepbias] Re-stamp AFTER sleeping so the sleep is not
    // billed as "work" on the next tick. The old code stamped before the
    // sleep, inflating elapsed by the sleep itself and compounding debt on
    // wall-clock instead of CPU-time — one reason measured duty drifted from
    // the target.
    last_ts = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    return 0;
}

@implementation ISHKernel (Scheduler)

- (void)enableCPUThrottleWithDutyCycle:(float)dutyCycle {
    if (dutyCycle <= 0.0f) dutyCycle = 0.01f;
    if (dutyCycle >= 1.0f) { [self disableCPUThrottle]; return; }
    float ratio = (1.0f - dutyCycle) / dutyCycle;
    int ratio_q16 = (int)(ratio * 65536.0f);
    if (ratio_q16 <= 0) ratio_q16 = 1;
    atomic_store_explicit(&g_throttle_tick_total, 0, memory_order_relaxed);
    atomic_store_explicit(&g_throttle_sleep_total, 0, memory_order_relaxed);
    atomic_store_explicit(&g_throttle_sleep_ns_total, 0, memory_order_relaxed);
    atomic_store_explicit(&g_throttle_elapsed_ns_total, 0, memory_order_relaxed);
    atomic_store_explicit(&g_throttle_last_log_ts, 0, memory_order_relaxed);
    atomic_store_explicit(&g_throttle_ratio_q16, ratio_q16, memory_order_release);
    ish_set_timer_tick_hook(ish_throttle_trampoline);
    NSLog(@"ISHKernel: [Throttle] ENABLED dutyCycle=%.0f%% ratio_q16=%d", dutyCycle * 100, ratio_q16);
}

- (void)disableCPUThrottle {
    uint64_t ticks = atomic_load_explicit(&g_throttle_tick_total, memory_order_relaxed);
    uint64_t sleeps = atomic_load_explicit(&g_throttle_sleep_total, memory_order_relaxed);
    uint64_t sleep_ns = atomic_load_explicit(&g_throttle_sleep_ns_total, memory_order_relaxed);
    atomic_store_explicit(&g_throttle_ratio_q16, 0, memory_order_release);
    uint64_t avg_us = sleeps > 0 ? (sleep_ns / sleeps / 1000) : 0;
    NSLog(@"ISHKernel: [Throttle] DISABLED — ticks=%llu sleeps=%llu avgSleep=%lluµs totalSleep=%.1fs",
          ticks, sleeps, avg_us, (double)sleep_ns / 1e9);
}

#pragma mark - Background CPU Governor (closed-loop sliding window)

// [T-ish-bg-cpu-governor] Closed-loop governor. iOS 26 background budget (empirical,
// IPS 2026-08-02): 48 CPU-s per 60s sliding window, enforced by kill.
// Sense what iOS bills (process-wide CPU via proc_pid_rusage), drive the
// Q16 throttle ratio as feedback so actuator inaccuracy cannot break safety.

// 10 Hz cadence: the sensor is cheap, and the same tick doubles as the
// BRAKE DRIVER — chained guest blocks never return to the dispatch loop's
// cycle-based INT_TIMER raiser (verified on device: a busy shell loop ran
// at 99% straight through RED with the hook never firing), so the governor
// must cpu_poke() running guests to force the tick hook to run. Poke
// cadence bounds the work quantum between sleeps: 100ms work + up to 2s
// clamped debt ≈ 5% duty floor in RED.
#define GOV_CADENCE_NS      (100ULL * 1000000ULL)   // 10 Hz sample + poke
#define GOV_SLOTS           601                     // 60s of samples + newest
#define GOV_RATE_LOOKBACK   10                      // R over last 10 samples (1s)
#define GOV_SOFT_CPU_S      30.0                    // GREEN below (predicted W)
#define GOV_HARD_CPU_S      38.0                    // RED at/above (predicted W)
#define GOV_RED_EXIT_CPU_S  32.0                    // leave RED below (actual W)
#define GOV_YELLOW_MIN_DUTY 0.15                    // YELLOW floor
#define GOV_RED_DUTY        0.03                    // RED hard brake
#define GOV_PREDICT_S       1.0                     // rate-prediction horizon
#define GOV_STARTUP_CAP_NS  (2ULL * 1000000000ULL)  // first 2s: duty capped at 0.5
#define GOV_LOG_INTERVAL_NS (5ULL * 1000000000ULL)  // periodic [Governor] status line

static dispatch_queue_t  g_gov_queue;
static dispatch_source_t g_gov_timer;
static uint64_t g_gov_cpu_ns[GOV_SLOTS];   // cumulative process CPU (ns), ring
static uint64_t g_gov_wall_ns[GOV_SLOTS];  // wall stamp per sample (see gov_tick)
static int      g_gov_head;                // next write slot
static int      g_gov_count;               // valid samples
static int      g_gov_zone;                // 0 GREEN / 1 YELLOW / 2 RED
static uint64_t g_gov_begin_ts;
static uint64_t g_gov_last_log_ts;
// [T-crash-heartbeat] Last tick's reading, published for
// backgroundCPUGovernorStatus (read from other threads).
static _Atomic int      g_gov_pub_running;
static _Atomic int      g_gov_pub_zone;
static _Atomic uint64_t g_gov_pub_w_ms;    // W in CPU-ms
static _Atomic uint64_t g_gov_pub_r_milli; // R x 1000
static _Atomic uint64_t g_gov_pub_t_ms;    // time since BEGIN

// Total process CPU time in ns via public mach APIs (libproc.h is not in
// the iOS SDK): MACH_TASK_BASIC_INFO carries user/system time of TERMINATED
// threads, TASK_THREAD_TIMES_INFO of LIVE threads — the sum is what iOS
// bills the process for. µs resolution is plenty at a 250ms cadence.
static uint64_t gov_process_cpu_ns(void) {
    mach_task_basic_info_data_t basic;
    mach_msg_type_number_t bcount = MACH_TASK_BASIC_INFO_COUNT;
    task_thread_times_info_data_t times;
    mach_msg_type_number_t tcount = TASK_THREAD_TIMES_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO,
                  (task_info_t)&basic, &bcount) != KERN_SUCCESS)
        return 0;
    if (task_info(mach_task_self(), TASK_THREAD_TIMES_INFO,
                  (task_info_t)&times, &tcount) != KERN_SUCCESS)
        return 0;
    uint64_t us = (uint64_t)basic.user_time.seconds   * 1000000ULL + basic.user_time.microseconds
                + (uint64_t)basic.system_time.seconds * 1000000ULL + basic.system_time.microseconds
                + (uint64_t)times.user_time.seconds   * 1000000ULL + times.user_time.microseconds
                + (uint64_t)times.system_time.seconds * 1000000ULL + times.system_time.microseconds;
    return us * 1000ULL;
}

static const char *gov_zone_name(int zone) {
    return zone == 2 ? "RED" : (zone == 1 ? "YELLOW" : "GREEN");
}

// [T-ish-throttle-poke] Force every running guest CPU out of chained block
// execution so the INT_TIMER tick hook actually runs. cpu_poke only sets an
// atomic flag (the same channel signal delivery uses), so this is safe under
// pids_lock and O(MAX_PID) over a flat array — ~µs per sweep.
//
// [T-ish-gov-trylock] TRYLOCK, never a blocking lock. The sweep itself is
// cheap, but ACQUIRING pids_lock is not when a guest is holding it: this
// runs on a 10 Hz dispatch timer, so a blocking wait puts the governor queue
// in the same queue as everything else contending for that lock. The
// 2026-08-23 20:11 crash caught this thread parked in __psynch_mutexwait
// behind a wedged waitpid — one more waiter making the convoy worse, for
// work that is pure optimisation.
//
// Skipping is free: the throttle ratio was already published with an atomic
// store BEFORE this call, so accuracy does not depend on the poke at all.
// The poke only makes chained guest code notice the new ratio sooner, and
// cpu_poke is a single idempotent atomic store — so a skipped tick is picked
// up by the next one 100ms later. Missing a poke costs latency, never
// correctness.
static void gov_poke_all_tasks(void) {
    if (trylock(&pids_lock) != 0)
        return;  // contended — next tick (100ms) will do it
    for (int i = 1; i < MAX_PID; i++) {
        struct pid *pid = pid_get(i);
        if (pid == NULL || pid->task == NULL) continue;
        cpu_poke(&pid->task->cpu);
    }
    unlock(&pids_lock);
}

// One controller step. Runs on g_gov_queue only.
static void gov_tick(void) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    uint64_t cpu = gov_process_cpu_ns();
    // Sensor failure (rusage returned 0): skip the sample entirely — pushing
    // a 0 would make the unsigned W subtraction underflow into permanent RED.
    if (cpu == 0) return;

    g_gov_cpu_ns[g_gov_head] = cpu;
    g_gov_wall_ns[g_gov_head] = now;
    int newest = g_gov_head;
    g_gov_head = (g_gov_head + 1) % GOV_SLOTS;
    if (g_gov_count < GOV_SLOTS) g_gov_count++;

    // W: CPU-s consumed across the window (up to 60s; shorter right after
    // begin, which matches the OS opening a fresh budget at backgrounding).
    //
    // [T-gov-wall-window] Walk back by WALL TIME, not sample count: dispatch
    // timers stall under suspension/pressure, so "600 samples ago" can be
    // wall-hours old. Counting samples would compress pre-suspension burn
    // into a fake 60s window and hold the throttle in RED for up to a
    // minute after resume, even though RunningBoard's real window drained
    // to ~zero during the suspension. Stop at the newest sample that is
    // ≥60s old (or the oldest available).
    int span = g_gov_count - 1;
    if (span < 1) return;  // need two samples
    int oldest = newest;
    for (int back = 1; back <= span; back++) {
        int idx = (newest - back + GOV_SLOTS) % GOV_SLOTS;
        oldest = idx;
        if (now - g_gov_wall_ns[idx] >= 60ULL * 1000000000ULL)
            break;
    }
    // Underflow-safe deltas: thread exit migrates time between the two
    // task_info counters with µs rounding, so the sum can dip momentarily.
    uint64_t base = g_gov_cpu_ns[oldest];
    double W = cpu > base ? (double)(cpu - base) / 1e9 : 0.0;

    // R: burn rate over the last ~1s (CPU-s per wall-s; >1 means multi-core),
    // over the ACTUAL wall span of the lookback samples (same stall logic).
    int rb = span < GOV_RATE_LOOKBACK ? span : GOV_RATE_LOOKBACK;
    int ridx = (newest - rb + GOV_SLOTS) % GOV_SLOTS;
    uint64_t rbase = g_gov_cpu_ns[ridx];
    uint64_t rwall = now - g_gov_wall_ns[ridx];
    double R = (cpu > rbase && rwall > 0)
        ? (double)(cpu - rbase) / (double)rwall : 0.0;
    double Wpred = W + R * GOV_PREDICT_S;

    // Zone selection with hysteresis: RED is entered on prediction, exited
    // only when ACTUAL W has drained below GOV_RED_EXIT_CPU_S. YELLOW→GREEN
    // needs 1 CPU-s of slack below the soft line — without it, Wpred
    // hovering at the boundary flaps zones at 10 Hz and every flap emits a
    // transition log line.
    int zone = g_gov_zone;
    if (zone == 2) {
        if (W < GOV_RED_EXIT_CPU_S)
            zone = (Wpred >= GOV_SOFT_CPU_S) ? 1 : 0;
    } else {
        if (Wpred >= GOV_HARD_CPU_S)      zone = 2;
        else if (Wpred >= GOV_SOFT_CPU_S) zone = 1;
        else if (zone == 1 && Wpred >= GOV_SOFT_CPU_S - 1.0) zone = 1;
        else                              zone = 0;
    }

    double duty;
    switch (zone) {
        case 2:  duty = GOV_RED_DUTY; break;
        case 1:  duty = 1.0 - ((Wpred - GOV_SOFT_CPU_S) / (GOV_HARD_CPU_S - GOV_SOFT_CPU_S))
                             * (1.0 - GOV_YELLOW_MIN_DUTY);
                 if (duty < GOV_YELLOW_MIN_DUTY) duty = GOV_YELLOW_MIN_DUTY;
                 break;
        default: duty = 1.0; break;
    }

    // Transition guard: for the first 2s after backgrounding cap duty at 0.5
    // in case some iOS version opens the budget window earlier than the
    // transition we observe.
    if (now - g_gov_begin_ts < GOV_STARTUP_CAP_NS && duty > 0.5) duty = 0.5;

    int ratio_q16 = 0;
    if (duty < 1.0) {
        float ratio = (float)((1.0 - duty) / duty);
        ratio_q16 = (int)(ratio * 65536.0f);
        if (ratio_q16 <= 0) ratio_q16 = 1;
    }
    atomic_store_explicit(&g_throttle_ratio_q16, ratio_q16, memory_order_release);

    // While braking, poke all running guests every tick — without this the
    // ratio is write-only for CPU-bound (chained) guest code.
    if (ratio_q16 > 0)
        gov_poke_all_tasks();

    double t = (double)(now - g_gov_begin_ts) / 1e9;
    atomic_store_explicit(&g_gov_pub_zone, zone, memory_order_relaxed);
    atomic_store_explicit(&g_gov_pub_w_ms, (uint64_t)(W * 1000.0), memory_order_relaxed);
    atomic_store_explicit(&g_gov_pub_r_milli, (uint64_t)(R * 1000.0), memory_order_relaxed);
    atomic_store_explicit(&g_gov_pub_t_ms, (uint64_t)(t * 1000.0), memory_order_relaxed);
    if (zone != g_gov_zone) {
        NSLog(@"ISHKernel: [Governor] zone %s→%s t=+%.1fs W=%.1fs R=%.2f pred=%.1fs duty=%.0f%%",
              gov_zone_name(g_gov_zone), gov_zone_name(zone), t, W, R, Wpred, duty * 100);
        g_gov_zone = zone;
        g_gov_last_log_ts = now;
    } else if (now - g_gov_last_log_ts >= GOV_LOG_INTERVAL_NS) {
        NSLog(@"ISHKernel: [Governor] t=+%.1fs W=%.1fs R=%.2f pred=%.1fs zone=%s duty=%.0f%%",
              t, W, R, Wpred, gov_zone_name(zone), duty * 100);
        g_gov_last_log_ts = now;
    }
}

- (void)beginBackgroundCPUGovernor {
    if (g_gov_timer) return;  // idempotent
    if (!g_gov_queue)
        g_gov_queue = dispatch_queue_create("com.openminis.ish.cpugovernor",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));

    g_gov_head = 0;
    g_gov_count = 0;
    g_gov_zone = 0;
    g_gov_begin_ts = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    g_gov_last_log_ts = g_gov_begin_ts;

    // Fresh throttle stats so the cold-start seed reflects THIS background
    // stint, and install the hook (ratio stays 0 until the first gov_tick
    // decides — GREEN start means full speed, per design).
    atomic_store_explicit(&g_throttle_tick_total, 0, memory_order_relaxed);
    atomic_store_explicit(&g_throttle_sleep_total, 0, memory_order_relaxed);
    atomic_store_explicit(&g_throttle_sleep_ns_total, 0, memory_order_relaxed);
    atomic_store_explicit(&g_throttle_elapsed_ns_total, 0, memory_order_relaxed);
    atomic_store_explicit(&g_throttle_last_log_ts, 0, memory_order_relaxed);
    ish_set_timer_tick_hook(ish_throttle_trampoline);

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_gov_queue);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0),
                              GOV_CADENCE_NS, 50ULL * 1000000ULL /* 50ms leeway */);
    dispatch_source_set_event_handler(timer, ^{ gov_tick(); });
    // Serialize the final ratio reset onto the governor queue so a
    // concurrent in-flight gov_tick cannot re-arm the throttle after end.
    dispatch_source_set_cancel_handler(timer, ^{
        atomic_store_explicit(&g_throttle_ratio_q16, 0, memory_order_release);
    });
    g_gov_timer = timer;
    atomic_store_explicit(&g_gov_pub_zone, 0, memory_order_relaxed);
    atomic_store_explicit(&g_gov_pub_w_ms, 0, memory_order_relaxed);
    atomic_store_explicit(&g_gov_pub_r_milli, 0, memory_order_relaxed);
    atomic_store_explicit(&g_gov_pub_t_ms, 0, memory_order_relaxed);
    atomic_store_explicit(&g_gov_pub_running, 1, memory_order_relaxed);
    dispatch_resume(timer);
    NSLog(@"ISHKernel: [Governor] BEGIN budget=48s/60s ceiling=%.0fs soft=%.0fs redExit=%.0fs cadence=%llums",
          GOV_HARD_CPU_S, GOV_SOFT_CPU_S, GOV_RED_EXIT_CPU_S, GOV_CADENCE_NS / 1000000ULL);
}

- (void)endBackgroundCPUGovernor {
    if (!g_gov_timer) return;
    uint64_t sleeps = atomic_load_explicit(&g_throttle_sleep_total, memory_order_relaxed);
    uint64_t sleep_ns = atomic_load_explicit(&g_throttle_sleep_ns_total, memory_order_relaxed);
    double t = (double)(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - g_gov_begin_ts) / 1e9;
    dispatch_source_cancel(g_gov_timer);
    g_gov_timer = nil;
    atomic_store_explicit(&g_gov_pub_running, 0, memory_order_relaxed);
    NSLog(@"ISHKernel: [Governor] END after %.1fs — lastZone=%s sleeps=%llu totalSleep=%.1fs",
          t, gov_zone_name(g_gov_zone), sleeps, (double)sleep_ns / 1e9);
}

- (NSDictionary<NSString *, id> *)backgroundCPUGovernorStatus {
    int zone = atomic_load_explicit(&g_gov_pub_zone, memory_order_relaxed);
    return @{
        @"running": @(atomic_load_explicit(&g_gov_pub_running, memory_order_relaxed) != 0),
        @"zone": @(gov_zone_name(zone)),
        @"windowCPU": @((double)atomic_load_explicit(&g_gov_pub_w_ms, memory_order_relaxed) / 1000.0),
        @"rate": @((double)atomic_load_explicit(&g_gov_pub_r_milli, memory_order_relaxed) / 1000.0),
        @"secondsInBackground": @((double)atomic_load_explicit(&g_gov_pub_t_ms, memory_order_relaxed) / 1000.0),
    };
}

- (void)getGuestProcessCount:(int *)processCount anonBytes:(int64_t *)anonBytes {
    // Guest pages are 1 << PAGE_BITS (4 KB); Darwin's own PAGE_SIZE is the
    // host's 16 KB, so spell the guest size out.
    if (anonBytes) *anonBytes = (int64_t)atomic_load(&anon_page_count) << PAGE_BITS;
    if (!processCount) return;
    *processCount = -1;
    if (!_isBooted) { *processCount = 0; return; }
    // Same pattern as gov_poke_all_tasks: never block on the process table.
    if (trylock(&pids_lock) != 0) return;
    int n = 0;
    for (int i = 1; i < MAX_PID; i++) {
        struct pid *pid = pid_get(i);
        if (pid != NULL && pid->task != NULL) n++;
    }
    unlock(&pids_lock);
    *processCount = n;
}

@end

#pragma mark - CPU Top diagnostic (per-thread CPU attribution, every 10 s)

// [T-ish-cpu-top] Answers "which thread is burning CPU right now, and what is
// it doing" from inside the app, in every scenario: foreground or background,
// fork storm or idle drain, iSH guest or app-side thread. A `bt all` or an
// Instruments trace needs Xcode attached and shows one instant; this samples
// continuously and lands in the daily log next to the [Governor] lines.
//
// Every 10 s: walk task_threads(), read THREAD_EXTENDED_INFO (cumulative
// user+system time, run state, pthread name), diff against the previous
// sample, rank by CPU delta and log the top 6. Threads that are iSH guest
// tasks are mapped back to guest pid / comm / last syscall by sweeping the
// pid table under a TRYLOCK of pids_lock — a diagnostic never blocks on a
// kernel lock; a skipped sweep just prints the host thread name.
//
// Two numbers make the line self-explanatory in the two very different
// hot-CPU regimes we have seen:
//   live%  = CPU of threads that still exist, i.e. the ranked list. A hot
//            long-lived thread (tsproxy, LoggingManager, the UI) shows here.
//   churn% = proc% - live%: CPU spent by threads that already exited — a
//            fork+exec storm, where each guest lives a few ms and the ranked
//            list looks innocent. That regime is then explained by the
//            forks/s and the path-cache counters on the same line (misses
//            split by reason: slot / gen / ttl / flags).
// Quiet below 25% of one core; a heartbeat every 60 s keeps idle visible.

#define CPUTOP_INTERVAL_NS  (10ULL * 1000000000ULL)
#define CPUTOP_TOP_N        6
#define CPUTOP_MIN_PROC_PCT 25.0
#define CPUTOP_MAX_THREADS  1024
#define CPUTOP_HEARTBEAT    6   // ticks: one line per minute even when quiet

typedef struct { mach_port_t port; uint64_t cpu_us; } cputop_prev_t;
typedef struct { mach_port_t port; uint64_t delta_us; int run_state; char name[MAXTHREADNAMESIZE]; } cputop_hot_t;
static dispatch_source_t g_cputop_timer;
static cputop_prev_t g_cputop_prev[CPUTOP_MAX_THREADS];
static int g_cputop_prev_n;
static uint64_t g_cputop_last_ts, g_cputop_last_proc_ns, g_cputop_last_forks, g_cputop_last_pc[6], g_cputop_last_fr[3];
static unsigned g_cputop_ticks;
static mach_port_t g_cputop_main_port;

static const char *cputop_syscall_name(unsigned nr) {
    switch (nr) {
        case 17: return "getcwd";   case 34: return "mkdirat";  case 35: return "unlinkat";
        case 56: return "openat";   case 57: return "close";    case 63: return "read";
        case 64: return "write";    case 73: return "ppoll";    case 78: return "readlinkat";
        case 79: return "fstatat";  case 80: return "fstat";    case 93: return "exit";
        case 94: return "exit_group"; case 98: return "futex";  case 101: return "nanosleep";
        case 124: return "sched_yield"; case 172: return "getpid"; case 202: return "accept";
        case 203: return "connect"; case 206: return "sendto";  case 207: return "recvfrom";
        case 214: return "brk";     case 215: return "munmap";  case 220: return "clone";
        case 221: return "execve";  case 222: return "mmap";    case 226: return "mprotect";
        case 260: return "wait4";   default: return "sys";
    }
}

static uint64_t cputop_prev_lookup(mach_port_t port) {
    for (int i = 0; i < g_cputop_prev_n; i++)
        if (g_cputop_prev[i].port == port) return g_cputop_prev[i].cpu_us;
    return 0;
}

// Fill guest details for the hot threads. TRYLOCK only: skipping is free.
static void cputop_describe_guests(cputop_hot_t *hot, int nhot, char out[][96], unsigned sysc_out[]) {
    for (int i = 0; i < nhot; i++) { out[i][0] = '\0'; sysc_out[i] = 0; }
    if (trylock(&pids_lock) != 0) return;
    for (int i = 1; i < MAX_PID; i++) {
        struct pid *p = pid_get(i);
        if (p == NULL || p->task == NULL) continue;
        struct task *t = p->task;
        // An exited (zombie / leaked) task's pthread_t is no longer valid to
        // query; only live tasks are mapped.
        if (t->zombie || t->exiting || t->thread == 0) continue;
        mach_port_t tp = pthread_mach_thread_np(t->thread);
        for (int h = 0; h < nhot; h++) {
            if (hot[h].port != tp) continue;
            char comm[17]; memcpy(comm, t->comm, 16); comm[16] = '\0';
            unsigned sysc = t->group ? atomic_load(&t->group->syscall_count) : 0;
            sysc_out[h] = t->syscall_restart_num;
            snprintf(out[h], 96, " guest pid=%d comm=%s last=%s(%u) sys=%u blk=%d",
                     t->pid, comm, cputop_syscall_name(t->syscall_restart_num),
                     t->syscall_restart_num, sysc, t->blocking ? 1 : 0);
        }
    }
    unlock(&pids_lock);
}

// [T-ish-freeze-watch] Freeze detector state, driven from cputop_tick (its
// queue is the only writer). Field case 2026-10-13: the guest made no fork and
// no syscall for 30 minutes while shell spawns waited; every host log kept
// running and none said so. Inputs are lock-free counters only - a frozen
// guest may be frozen because a kernel lock is held.
static struct ish_freeze_watch g_freeze_watch;
static _Atomic int64_t g_freeze_frozen_for_s;   // published for the heartbeat

// Host samplers on their own queues report a tick here (ISHKernel
// +noteSamplerTick:). If one goes silent for 2x its period, this sampler -
// which may still be running - says so.
#define SAMPLER_SLOTS 1
static const char *const k_sampler_names[SAMPLER_SLOTS] = { "PortMonitor/ResourceTrack" };
static const uint64_t k_sampler_period_ns[SAMPLER_SLOTS] = { 60ULL * 1000000000ULL };
static _Atomic uint64_t g_sampler_last_ns[SAMPLER_SLOTS];
static uint64_t g_sampler_reported_ns[SAMPLER_SLOTS];   // 0 = not currently reported silent
// Last freeze_watch_tick and the end of the last long gap between ticks. A
// gap means the app was suspended: no sampler ran, so silence is measured
// from the resume, not from before it.
static uint64_t g_freeze_prev_tick_ns, g_freeze_resumed_ns;

static void freeze_watch_tick(uint64_t now, uint64_t forks, unsigned nthreads) {
    uint64_t syscalls = atomic_load_explicit(&ish_guest_syscalls, memory_order_relaxed);
    int64_t live = atomic_load_explicit(&ish_live_guest_procs, memory_order_relaxed);
    uint64_t pending_since = ISHShellSpawnPendingSinceNs();
    uint64_t was_frozen_s = ish_freeze_watch_frozen_for_s(&g_freeze_watch, now);
    struct ish_freeze_sample s = { .now_ns = now, .forks = forks, .syscalls = syscalls,
                                   .live_procs = live, .spawn_pending_since_ns = pending_since };
    enum ish_freeze_event e = ish_freeze_watch_step(&g_freeze_watch, s);
    uint64_t frozen_s = ish_freeze_watch_frozen_for_s(&g_freeze_watch, now);
    atomic_store_explicit(&g_freeze_frozen_for_s, (int64_t)frozen_s, memory_order_relaxed);
    uint64_t pending_s = pending_since && now > pending_since ? (now - pending_since) / 1000000000ULL : 0;
    switch (e) {
        case ISH_FREEZE_ENTERED:
            NSLog(@"ISHKernel: [iSH][FREEZE] no guest progress for %llus while a spawn has waited %llus - liveProcs=%lld forks=%llu syscalls=%llu hostThreads=%u. Shell commands will not start or exit until the guest recovers or the app restarts.",
                  frozen_s, pending_s, live, forks, syscalls, nthreads);
            break;
        case ISH_FREEZE_STILL:
            NSLog(@"ISHKernel: [iSH][FREEZE] still frozen for %llus - spawn waiting %llus, liveProcs=%lld",
                  frozen_s, pending_s, live);
            break;
        case ISH_FREEZE_RECOVERED:
            NSLog(@"ISHKernel: [iSH][FREEZE] recovered after %llus without progress", was_frozen_s);
            break;
        case ISH_FREEZE_NONE:
            break;
    }

    if (g_freeze_prev_tick_ns != 0 && now - g_freeze_prev_tick_ns > 3 * CPUTOP_INTERVAL_NS)
        g_freeze_resumed_ns = now;
    g_freeze_prev_tick_ns = now;
    for (int i = 0; i < SAMPLER_SLOTS; i++) {
        uint64_t last = atomic_load_explicit(&g_sampler_last_ns[i], memory_order_relaxed);
        if (last == 0 || now < last) continue;   // not started yet
        uint64_t since = last > g_freeze_resumed_ns ? last : g_freeze_resumed_ns;
        uint64_t silent = now - since;
        if (silent >= 2 * k_sampler_period_ns[i]) {
            if (g_sampler_reported_ns[i] == 0
                || now - g_sampler_reported_ns[i] >= (uint64_t)ISH_FREEZE_REMIND_S * 1000000000ULL) {
                NSLog(@"ISHKernel: [iSH][SAMPLER-STALL] %s silent for %llus (period %llus)",
                      k_sampler_names[i], silent / 1000000000ULL, k_sampler_period_ns[i] / 1000000000ULL);
                g_sampler_reported_ns[i] = now;
            }
        } else if (g_sampler_reported_ns[i] != 0) {
            NSLog(@"ISHKernel: [iSH][SAMPLER-STALL] %s ticking again", k_sampler_names[i]);
            g_sampler_reported_ns[i] = 0;
        }
    }
}

// [FIX-261020-03] Guest listening sockets after the app was suspended.
//
// Field case 2026-10-19 22:50: Minis was suspended for 185 s; iOS reclaimed
// ("defunct") the listening sockets of two guest `python3` HTTP servers. On
// resume the host kqueue kept reporting them readable and accept() kept
// failing, so each server looped ppoll -> accept4 with no wait: two cores at
// 92-100% for 50 minutes, 290 M syscalls, thermal "serious".
//
// iSH has sockrestart_on_suspend/on_resume for this, but its resume binds the
// new socket without listen(), so the guest would be left with a socket that
// can never accept - and the submodule is not ours to change here. Instead,
// the guest's TCP listeners are rebuilt from the app side, in place:
//   - found through the pid table (TRYLOCK only, like every sampler here):
//     socket fds whose iSH listen record (fd->sockrestart.listen) is set;
//   - their address is remembered on every CPUTop tick, because a defunct
//     socket may no longer answer getsockname();
//   - rebuilt by dup2()ing a fresh socket onto the same host fd (which closes
//     the reclaimed one, frees the port, and wakes any thread blocked on it),
//     then bind + listen on the same address with the old O_NONBLOCK /
//     FD_CLOEXEC / IPV6_V6ONLY. The guest keeps its fd; its next ppoll
//     registers the new socket.
// Triggers: a resume (this 10 s timer fired > LISTEN_RESUME_GAP_NS after the
// previous tick, i.e. the process was not running - a scene going to the
// background while audio keeps the app running does not count), and, as a
// backstop, a guest thread spinning in ppoll/accept for two samples in a row.
// Limit: an epoll-based server (node) registered the old socket once, at
// epoll_ctl; after a rebuild it stops seeing connections instead of spinning.
extern const struct fd_ops socket_fdops;

#define LISTEN_MAX              32
#define LISTEN_RESUME_GAP_NS    (30ULL * 1000000000ULL)   // 3 missed CPUTop ticks
#define LISTEN_SPIN_PCT         80.0
#define LISTEN_SPIN_TICKS       2                          // consecutive samples
#define LISTEN_SPIN_COOLDOWN_NS (300ULL * 1000000000ULL)

typedef struct {
    const struct fd *fd;     // identity only, never dereferenced from here
    int real_fd;
    struct sockaddr_storage addr;
    socklen_t addr_len;
} listen_snap_t;
static listen_snap_t g_listen_snap[LISTEN_MAX];
static int g_listen_snap_n;
static uint64_t g_listen_last_cont_ns;
static uint64_t g_listen_last_rebuild_ns;
static int g_listen_spin_ticks;

// Retained socket fds the guest has called listen() on. Caller fd_close()s
// each one. -1 when pids_lock is contended (try again next tick).
static int listen_collect(struct fd **out, int max) {
    if (trylock(&pids_lock) != 0) return -1;
    int n = 0;
    for (int i = 1; i < MAX_PID && n < max; i++) {
        struct pid *p = pid_get(i);
        if (p == NULL || p->task == NULL) continue;
        struct task *t = p->task;
        if (t->zombie || t->exiting || t->files == NULL) continue;
        struct fdtable *table = t->files;
        if (trylock(&table->lock) != 0) continue;
        for (unsigned f = 0; f < table->size && n < max; f++) {
            struct fd *fd = table->files[f];
            if (fd == NULL || fd->ops != &socket_fdops) continue;
            if (list_null(&fd->sockrestart.listen)) continue;   // never listened
            bool seen = false;
            for (int k = 0; k < n; k++) if (out[k] == fd) { seen = true; break; }
            if (!seen) out[n++] = fd_retain(fd);
        }
        unlock(&table->lock);
    }
    unlock(&pids_lock);
    return n;
}

// Remember each listener's address while it can still be read.
static void listen_snapshot(void) {
    struct fd *fds[LISTEN_MAX];
    int n = listen_collect(fds, LISTEN_MAX);
    if (n < 0) return;
    listen_snap_t fresh[LISTEN_MAX];
    int m = 0;
    for (int i = 0; i < n; i++) {
        listen_snap_t s = {.fd = fds[i], .real_fd = fds[i]->real_fd, .addr_len = sizeof(struct sockaddr_storage)};
        if (getsockname(s.real_fd, (struct sockaddr *)&s.addr, &s.addr_len) == 0
            && (s.addr.ss_family == AF_INET || s.addr.ss_family == AF_INET6)) {
            fresh[m++] = s;
        } else {
            // Unreadable now (reclaimed?): keep what was known before.
            for (int k = 0; k < g_listen_snap_n; k++)
                if (g_listen_snap[k].fd == s.fd && g_listen_snap[k].real_fd == s.real_fd) { fresh[m++] = g_listen_snap[k]; break; }
        }
        fd_close(fds[i]);
    }
    memcpy(g_listen_snap, fresh, sizeof(listen_snap_t) * m);
    g_listen_snap_n = m;
}

static void listen_rebuild_all(const char *why) {
    struct fd *fds[LISTEN_MAX];
    int n = listen_collect(fds, LISTEN_MAX);
    if (n < 0) {
        NSLog(@"ISHKernel: [ListenRestart] %s: pid table busy, retry next tick", why);
        return;
    }
    g_listen_last_rebuild_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    if (n == 0) {
        NSLog(@"ISHKernel: [ListenRestart] %s: no guest listener", why);
        return;
    }
    for (int i = 0; i < n; i++) {
        struct fd *fd = fds[i];
        int rfd = fd->real_fd;
        int acc = -1; socklen_t alen = sizeof acc;
        int acc_err = getsockopt(rfd, SOL_SOCKET, SO_ACCEPTCONN, &acc, &alen) == 0 ? 0 : errno;
        struct sockaddr_storage addr; socklen_t len = sizeof addr;
        const char *from = "live";
        if (getsockname(rfd, (struct sockaddr *)&addr, &len) != 0
            || (addr.ss_family != AF_INET && addr.ss_family != AF_INET6)) {
            from = NULL;
            for (int k = 0; k < g_listen_snap_n; k++) {
                if (g_listen_snap[k].fd == fd && g_listen_snap[k].real_fd == rfd) {
                    addr = g_listen_snap[k].addr; len = g_listen_snap[k].addr_len; from = "snapshot";
                    break;
                }
            }
        }
        if (from == NULL) {
            // No address to rebuild on (it died before a snapshot was taken).
            // A healthy listener always answers getsockname(), so this one is
            // broken; swap in a fresh unbound socket so that at least the
            // guest stops spinning on it - it is never readable, and accept()
            // fails - instead of leaving a busy loop behind.
            int quiet = socket(AF_INET, SOCK_STREAM, 0);
            int rc = (quiet >= 0 && dup2(quiet, rfd) >= 0) ? 0 : errno;
            if (quiet >= 0) close(quiet);
            NSLog(@"ISHKernel: [ListenRestart] %s: fd %d address unknown (acceptconn=%d err=%d) -> %@",
                  why, rfd, acc, acc_err,
                  rc ? [NSString stringWithFormat:@"neutralize FAILED errno=%d", rc] : @"neutralized (no busy poll; the server cannot accept until restarted)");
            fd_close(fd);
            continue;
        }
        int port = ntohs(addr.ss_family == AF_INET ? ((struct sockaddr_in *)&addr)->sin_port
                                                   : ((struct sockaddr_in6 *)&addr)->sin6_port);
        int fl = fcntl(rfd, F_GETFL);
        if (fl < 0) fl = (fd->flags & O_NONBLOCK_) ? O_NONBLOCK : 0;
        int fdfl = fcntl(rfd, F_GETFD);
        int v6only = -1; socklen_t vlen = sizeof v6only;
        if (addr.ss_family == AF_INET6) getsockopt(rfd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, &vlen);

        int fresh = socket(addr.ss_family, SOCK_STREAM, 0);
        if (fresh < 0 || dup2(fresh, rfd) < 0) {
            NSLog(@"ISHKernel: [ListenRestart] %s: port %d socket/dup2 failed errno=%d", why, port, errno);
            if (fresh >= 0) close(fresh);
            fd_close(fd);
            continue;
        }
        close(fresh);
        int one = 1;
        setsockopt(rfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
        if (v6only >= 0) setsockopt(rfd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, sizeof v6only);
        int bind_err = bind(rfd, (struct sockaddr *)&addr, len) == 0 ? 0 : errno;
        int listen_err = bind_err ? -1 : (listen(rfd, SOMAXCONN) == 0 ? 0 : errno);
        if (fl >= 0) fcntl(rfd, F_SETFL, fl);
        if (fdfl >= 0) fcntl(rfd, F_SETFD, fdfl);
        NSLog(@"ISHKernel: [ListenRestart] %s: fd %d port %d (%s addr, was acceptconn=%d err=%d) -> %@",
              why, rfd, port, from, acc, acc_err,
              bind_err ? [NSString stringWithFormat:@"bind FAILED errno=%d (socket left unbound: accept fails, no busy poll)", bind_err]
                       : listen_err ? [NSString stringWithFormat:@"listen FAILED errno=%d", listen_err] : @"listening again");
        fd_close(fd);
    }
}

// Once per CPUTop tick, before anything that may return early.
static void listen_watch_tick(void) {
    uint64_t cont = clock_gettime_nsec_np(CLOCK_MONOTONIC);   // counts time the process was not running
    uint64_t gap = g_listen_last_cont_ns ? cont - g_listen_last_cont_ns : 0;
    g_listen_last_cont_ns = cont;
    if (gap > LISTEN_RESUME_GAP_NS) {
        char why[64];
        snprintf(why, sizeof why, "resumed after %llus", gap / 1000000000ULL);
        listen_rebuild_all(why);
        g_listen_spin_ticks = 0;
    }
    listen_snapshot();
}

// Backstop: a guest thread burning CPU in the accept loop's syscalls.
static void listen_spin_check(const cputop_hot_t *hot, int nhot, const unsigned *sysc, double ival) {
    bool spinning = false;
    for (int h = 0; h < nhot; h++) {
        double pct = 100.0 * (double)hot[h].delta_us / 1e6 / ival;
        unsigned s = sysc[h];
        // aarch64: 73 ppoll, 72 pselect6, 22 epoll_pwait, 202 accept, 242 accept4
        if (pct >= LISTEN_SPIN_PCT && (s == 73 || s == 72 || s == 22 || s == 202 || s == 242)) { spinning = true; break; }
    }
    g_listen_spin_ticks = spinning ? g_listen_spin_ticks + 1 : 0;
    if (g_listen_spin_ticks < LISTEN_SPIN_TICKS) return;
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    if (g_listen_last_rebuild_ns && now - g_listen_last_rebuild_ns < LISTEN_SPIN_COOLDOWN_NS) return;
    NSLog(@"ISHKernel: [ListenSpin] a guest thread has spun in poll/accept at >=%.0f%% for %d samples; rebuilding guest listeners", LISTEN_SPIN_PCT, g_listen_spin_ticks);
    listen_rebuild_all("spin backstop");
    g_listen_spin_ticks = 0;
}

static void cputop_tick(void) {
    listen_watch_tick();   // [FIX-261020-03]
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    uint64_t proc_ns = gov_process_cpu_ns();
    uint64_t forks = atomic_load(&ish_guest_forks);
    uint64_t pc[6]; path_cache_stats(pc);
    uint64_t fr[3]; ish_fork_rate_stats(&fr[0], &fr[1], &fr[2]);   // [T-ish-fork-rate] throttled, bypassed, slept ns
    g_cputop_ticks++;

    thread_act_array_t threads = NULL; mach_msg_type_number_t nthreads = 0;
    kern_return_t threads_kr = task_threads(mach_task_self(), &threads, &nthreads);
    // [T-ish-freeze-watch] Before any early return: lock-free counters only.
    freeze_watch_tick(now, forks, threads_kr == KERN_SUCCESS ? nthreads : 0);
    if (threads_kr != KERN_SUCCESS) return;

    cputop_hot_t hot[CPUTOP_TOP_N]; int nhot = 0;
    uint64_t live_us = 0;
    cputop_prev_t next[CPUTOP_MAX_THREADS]; int next_n = 0;
    for (mach_msg_type_number_t i = 0; i < nthreads; i++) {
        thread_extended_info_data_t info; mach_msg_type_number_t cnt = THREAD_EXTENDED_INFO_COUNT;
        if (thread_info(threads[i], THREAD_EXTENDED_INFO, (thread_info_t)&info, &cnt) == KERN_SUCCESS) {
            // pth_user_time / pth_system_time are cumulative NANOSECONDS (uint64_t)
            // in thread_extended_info, not time_value_t.
            uint64_t cpu_us = (info.pth_user_time + info.pth_system_time) / 1000ULL;
            uint64_t prev = cputop_prev_lookup(threads[i]);
            uint64_t delta = cpu_us > prev ? cpu_us - prev : cpu_us;   // port names recycle: never negative
            live_us += delta;
            if (next_n < CPUTOP_MAX_THREADS) { next[next_n].port = threads[i]; next[next_n].cpu_us = cpu_us; next_n++; }
            // keep the top N by delta (tiny insertion sort)
            int pos = nhot;
            while (pos > 0 && hot[pos - 1].delta_us < delta) pos--;
            if (pos < CPUTOP_TOP_N) {
                for (int k = (nhot < CPUTOP_TOP_N ? nhot : CPUTOP_TOP_N - 1); k > pos; k--) hot[k] = hot[k - 1];
                hot[pos].port = threads[i]; hot[pos].delta_us = delta; hot[pos].run_state = info.pth_run_state;
                strlcpy(hot[pos].name, info.pth_name[0] ? info.pth_name : (threads[i] == g_cputop_main_port ? "main" : "-"), sizeof hot[pos].name);
                if (nhot < CPUTOP_TOP_N) nhot++;
            }
        }
        // The ports are OURS to release (Mach port leak per fork otherwise).
        mach_port_deallocate(mach_task_self(), threads[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)threads, nthreads * sizeof(thread_t));
    memcpy(g_cputop_prev, next, next_n * sizeof(cputop_prev_t)); g_cputop_prev_n = next_n;

    if (g_cputop_last_ts == 0) {   // first sample only seeds the baselines
        g_cputop_last_ts = now; g_cputop_last_proc_ns = proc_ns; g_cputop_last_forks = forks;
        memcpy(g_cputop_last_pc, pc, sizeof pc); memcpy(g_cputop_last_fr, fr, sizeof fr); return;
    }
    double ival = (double)(now - g_cputop_last_ts) / 1e9; if (ival <= 0) ival = 1;
    double proc_pct = 100.0 * (double)(proc_ns > g_cputop_last_proc_ns ? proc_ns - g_cputop_last_proc_ns : 0) / 1e9 / ival;
    double live_pct = 100.0 * (double)live_us / 1e6 / ival;
    double churn_pct = proc_pct > live_pct ? proc_pct - live_pct : 0;
    uint64_t dforks = forks - g_cputop_last_forks, dpc[6], dfr[3];
    for (int k = 0; k < 6; k++) dpc[k] = pc[k] - g_cputop_last_pc[k];
    for (int k = 0; k < 3; k++) dfr[k] = fr[k] - g_cputop_last_fr[k];
    g_cputop_last_ts = now; g_cputop_last_proc_ns = proc_ns; g_cputop_last_forks = forks; memcpy(g_cputop_last_pc, pc, sizeof pc); memcpy(g_cputop_last_fr, fr, sizeof fr);

    if (proc_pct < CPUTOP_MIN_PROC_PCT && (g_cputop_ticks % CPUTOP_HEARTBEAT) != 0) { g_listen_spin_ticks = 0; return; }

    char guest[CPUTOP_TOP_N][96]; unsigned guest_sysc[CPUTOP_TOP_N];
    cputop_describe_guests(hot, nhot, guest, guest_sysc);
    listen_spin_check(hot, nhot, guest_sysc, ival);   // [FIX-261020-03]
    NSMutableString *line = [NSMutableString stringWithFormat:
        @"ISHKernel: [CPUTop] proc=%.0f%% live=%.0f%% churn=%.0f%% threads=%u ival=%.1fs forks=+%llu (%.0f/s) forkrate thr=+%llu byp=+%llu slept=%.0fms pathcache hit=+%llu miss=+%llu[slot=%llu gen=%llu ttl=%llu flags=%llu] inval=+%llu",
        proc_pct, live_pct, churn_pct, nthreads, ival, dforks, dforks / ival, dfr[0], dfr[1], (double)dfr[2] / 1e6,
        dpc[0], dpc[1] + dpc[2] + dpc[3] + dpc[4], dpc[1], dpc[2], dpc[3], dpc[4], dpc[5]];
    for (int h = 0; h < nhot; h++) {
        if (hot[h].delta_us == 0) break;
        [line appendFormat:@" | #%d %s %.1f%%%s%s", h + 1, hot[h].name, 100.0 * (double)hot[h].delta_us / 1e6 / ival,
            hot[h].run_state == TH_STATE_RUNNING ? " R" : "", guest[h]];
    }
    NSLog(@"%@", line);
}

// [T-ish-fork-rate] Fork-rate governor, driven by thermal state.
//
// A 40-way fork+exec storm forks ~1200/s on an iPhone at ~4.2 ms CPU each
// (§18.2): every core busy, thermal "serious" within a minute, and the agent's
// own shell_execute / tsproxy crawl behind it (analysis §20, 2026-09-19). The
// kernel-side token bucket (kernel/fork.c) delays heavy forkers to the limit
// and lets light ones (a fresh tool-call shell) through; here the limit only
// follows the device's thermal state. Nominal already caps a runaway storm at
// roughly two cores' worth of exec work; serious/critical squeeze it harder
// so the phone can cool down while staying responsive.
static unsigned minis_fork_rate_for_thermal(NSProcessInfoThermalState st) {
    switch (st) {
        case NSProcessInfoThermalStateNominal:  return 400;
        case NSProcessInfoThermalStateFair:     return 250;
        case NSProcessInfoThermalStateSerious:  return 120;
        case NSProcessInfoThermalStateCritical: return 60;
    }
    return 250;
}

static void minis_fork_rate_apply(const char *why) {
    NSProcessInfoThermalState st = [NSProcessInfo processInfo].thermalState;
    unsigned rate = minis_fork_rate_for_thermal(st);
    ish_set_fork_rate_limit(rate, rate * 2);
    NSLog(@"ISHKernel: [ForkRate] thermal=%ld -> limit %u/s burst %u (%s)", (long)st, rate, rate * 2, why);
}

void ish_fork_rate_governor_start(void) {
    static BOOL started = NO;
    if (started) return;
    started = YES;
    minis_fork_rate_apply("start");
    [[NSNotificationCenter defaultCenter] addObserverForName:NSProcessInfoThermalStateDidChangeNotification
                                                      object:nil queue:nil
                                                  usingBlock:^(NSNotification *note) { minis_fork_rate_apply("thermal change"); }];
}

void ish_cpu_top_start(void) {
    if (g_cputop_timer) return;
    // pthread_main_thread_np() is not in the iOS SDK; the main queue always
    // runs on the main thread, so capture its port from there.
    dispatch_async(dispatch_get_main_queue(), ^{ g_cputop_main_port = pthread_mach_thread_np(pthread_self()); });
    dispatch_queue_t q = dispatch_queue_create("com.openminis.ish.cputop",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    g_cputop_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(g_cputop_timer, dispatch_time(DISPATCH_TIME_NOW, CPUTOP_INTERVAL_NS),
                              CPUTOP_INTERVAL_NS, 1ULL * 1000000000ULL /* 1s leeway */);
    dispatch_source_set_event_handler(g_cputop_timer, ^{ cputop_tick(); });
    dispatch_resume(g_cputop_timer);
    NSLog(@"ISHKernel: [CPUTop] started interval=%llus topN=%d minProc=%.0f%%", CPUTOP_INTERVAL_NS / 1000000000ULL, CPUTOP_TOP_N, CPUTOP_MIN_PROC_PCT);
}

@implementation ISHKernel (GuestListeners)

- (NSInteger)debugBreakGuestListeners {
    struct fd *fds[LISTEN_MAX];
    int n = listen_collect(fds, LISTEN_MAX);
    if (n < 0) return -1;
    for (int i = 0; i < n; i++) {
        // shutdown() on a listening socket is ENOTCONN on Darwin, so instead
        // the listener is swapped for a dead endpoint: the port is freed (as
        // when iOS reclaims it), the fd stays readable (EOF) and accept()
        // fails - the state the field case spun in - and getsockname() no
        // longer gives the TCP address, so the rebuild has to use its
        // snapshot.
        int sp[2];
        int rc = socketpair(AF_UNIX, SOCK_STREAM, 0, sp);
        if (rc == 0) {
            shutdown(sp[0], SHUT_RDWR);
            rc = dup2(sp[0], fds[i]->real_fd) < 0 ? -1 : 0;
            close(sp[0]);
            close(sp[1]);
        }
        NSLog(@"ISHKernel: [ListenRestart] fault injection: fd %d replaced by a dead endpoint rc=%d errno=%d", fds[i]->real_fd, rc, rc ? errno : 0);
        fd_close(fds[i]);
    }
    return n;
}

@end

@implementation ISHKernel (FreezeWatch)

- (NSInteger)guestFrozenForSeconds {
    return (NSInteger)atomic_load_explicit(&g_freeze_frozen_for_s, memory_order_relaxed);
}

- (NSInteger)liveGuestProcessCount {
    return (NSInteger)atomic_load_explicit(&ish_live_guest_procs, memory_order_relaxed);
}

+ (void)noteSamplerTick:(NSInteger)slot {
    if (slot < 0 || slot >= SAMPLER_SLOTS) return;
    atomic_store_explicit(&g_sampler_last_ns[slot], clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW), memory_order_relaxed);
}

@end

@implementation ISHKernel (PathReverse)

- (void)installPathReverseHandler:(ISHPathReverseHandler)handler {
    if (handler == nil) {
        fakefs_set_path_reverse_hook(NULL);
        atomic_store_explicit(&g_path_reverse_block, NULL, memory_order_release);
        return;
    }
    ISHPathReverseHandler copied = [handler copy];
    void *raw = (void *)CFBridgingRetain(copied);  /* retained forever */
    atomic_store_explicit(&g_path_reverse_block, raw, memory_order_release);
    fakefs_set_path_reverse_hook(ish_path_reverse_trampoline);
}

@end

@implementation ISHKernel (PathTranslate)

- (void)installPathTranslateHandler:(ISHPathTranslateHandler)handler {
    /* Lifetime model: every installed block is retained forever. The
     * trampoline runs on iSH worker threads with no available lock or
     * RCU-like primitive — releasing a replaced block while another
     * thread is mid-call is racy. In practice installPathTranslateHandler:
     * is expected to be called at most a handful of times (typically once
     * at boot), so the leak is bounded and trivial. The C-level hook
     * function pointer can still be cleared (handler == nil) to disable
     * dispatch without touching block memory.
     *
     * Sequence:
     *   - detach (handler == nil): clear hook fn ptr FIRST so no new
     *     trampoline call dispatches, then swap block pointer to NULL.
     *     The previously-installed block stays retained (leaked).
     *   - attach: store new block pointer FIRST, then install the
     *     trampoline. A concurrent trampoline that loaded NULL before
     *     the swap simply returns false and falls through. */
    if (handler == nil) {
        fakefs_set_path_translate_hook(NULL);
        atomic_store_explicit(&g_path_translate_block, NULL, memory_order_release);
        return;
    }
    ISHPathTranslateHandler copied = [handler copy];
    void *raw = (void *)CFBridgingRetain(copied);  /* retained forever */
    atomic_store_explicit(&g_path_translate_block, raw, memory_order_release);
    fakefs_set_path_translate_hook(ish_path_translate_trampoline);
}

@end

// MARK: - [T-netfs-host-call] Network mounts

#include "ish/fs/netfs.h"
#import "librclone.h"

// Thin adapters from iSH's netfs host-callback table to the Go netfs
// exports. Both sides speak positive Linux errnos; nothing to translate.

static int netfs_host_attach(const char *source, const char *options, uint64_t *out_handle) {
    return MinisNetfsAttach((char *)source, (char *)options, out_handle);
}

static void netfs_host_detach(uint64_t handle) {
    MinisNetfsDetach(handle);
}

static int netfs_host_stat(uint64_t handle, const char *path, uint64_t call, uint64_t budget_key,
                           struct netfs_host_attr *out) {
    uint64_t size = 0;
    int64_t sec = 0;
    int32_t nsec = 0, is_dir = 0;
    int err = MinisNetfsStat(handle, (char *)path, call, budget_key, &size, &sec, &nsec, &is_dir);
    if (err != 0)
        return err;
    out->size = size;
    out->mtime_sec = sec;
    out->mtime_nsec = nsec;
    out->is_dir = is_dir != 0;
    return 0;
}

static int netfs_host_readdir(uint64_t handle, const char *path, uint64_t call, uint64_t budget_key,
                              struct netfs_host_dirent **out, size_t *out_count) {
    minis_netfs_dirent *items = NULL;
    size_t count = 0;
    int err = MinisNetfsReadDir(handle, (char *)path, call, budget_key, &items, &count);
    if (err != 0)
        return err;
    struct netfs_host_dirent *entries = calloc(count ? count : 1, sizeof(*entries));
    if (entries == NULL) {
        MinisNetfsFreeDirents(items);
        return ENOMEM;
    }
    for (size_t i = 0; i < count; i++) {
        strlcpy(entries[i].name, items[i].name, sizeof(entries[i].name));
        entries[i].attr.size = items[i].size;
        entries[i].attr.mtime_sec = items[i].mtime_sec;
        entries[i].attr.mtime_nsec = items[i].mtime_nsec;
        entries[i].attr.is_dir = items[i].is_dir != 0;
    }
    MinisNetfsFreeDirents(items);
    *out = entries;
    *out_count = count;
    return 0;
}

static void netfs_host_free_dirents(struct netfs_host_dirent *entries) {
    free(entries);
}

static int netfs_host_read(uint64_t handle, const char *path, uint64_t offset, void *buf, size_t len,
                           uint64_t call, uint64_t budget_key, size_t *out_n) {
    return MinisNetfsRead(handle, (char *)path, offset, buf, len, call, budget_key, out_n);
}

static void netfs_host_cancel(uint64_t call) {
    MinisNetfsCancel(call);
}

static int netfs_host_status(uint64_t handle, char *buf, size_t size) {
    return MinisNetfsStatus(handle, buf, size);
}

// Go → dmesg: state-change lines only.
static void netfs_host_log(const char *line) {
    netfs_log_transition(line);
    NSLog(@"[Netfs] %s", line);
}

static void netfs_install_host_callbacks_once(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // No MinisRcloneInitialize here: netfs builds its backends with
        // RegInfo.NewFs and needs no rclone config, and RcloneBridge owns
        // that one-time initialisation for the backup feature.
        MinisNetfsSetLogger(netfs_host_log);
        static const struct netfs_host_ops ops = {
            .abi = NETFS_HOST_ABI,
            .size = sizeof(struct netfs_host_ops),
            .attach = netfs_host_attach,
            .detach = netfs_host_detach,
            .stat = netfs_host_stat,
            .readdir = netfs_host_readdir,
            .free_dirents = netfs_host_free_dirents,
            .read = netfs_host_read,
            .cancel = netfs_host_cancel,
            .status = netfs_host_status,
        };
        int err = netfs_set_host_ops(&ops);
        NSLog(@"ISHKernel: netfs host callbacks installed (err=%d)", err);
    });
}

@implementation ISHKernel (Netfs)

- (int)netfsMountAt:(NSString *)point source:(NSString *)source mountID:(NSString *)mountID {
    if (!self.isBooted) {
        NSLog(@"ISHKernel: netfs mount %@ failed — kernel not booted", point);
        return -1;
    }
    netfs_install_host_callbacks_once();
    // Display-only options: the timeouts the Go side applies (design §6),
    // in NFS units (timeo is tenths of a second). No credentials here.
    NSString *options = [NSString stringWithFormat:@"id=%@,soft,timeo=80,retrans=0,actimeo=30", mountID];
    int err = netfs_mount(point.fileSystemRepresentation, source.UTF8String, options.UTF8String);
    NSLog(@"ISHKernel: netfs mount %@ (%@) -> %d", point, source, err);
    return err;
}

- (int)netfsUnmountAt:(NSString *)point {
    if (!self.isBooted) {
        return -1;
    }
    int err = netfs_umount(point.fileSystemRepresentation);
    NSLog(@"ISHKernel: netfs umount %@ -> %d", point, err);
    return err;
}

@end

// MARK: - [FEAT-261020-07] Transparent TCP forwarding (deps/ish fs/xnet.h)

#include "ish/fs/xnet.h"


// Copies an NSArray of strings into a C array that lives as long as `keep`;
// ish_xnet_set_routes copies the strings before it returns.
static const char **xnet_c_strings(NSArray<NSString *> *list, NSMutableArray *keep) {
    if (list.count == 0)
        return NULL;
    const char **out = calloc(list.count, sizeof(char *));
    for (NSUInteger i = 0; i < list.count; i++) {
        NSData *d = [list[i] dataUsingEncoding:NSUTF8StringEncoding];
        NSMutableData *z = [d mutableCopy];
        [z appendBytes:"" length:1];
        [keep addObject:z];
        out[i] = z.bytes;
    }
    return out;
}

@implementation ISHKernel (TransparentNet)

+ (int)xnetConfigureEntryPort:(uint16_t)port
                     username:(NSString *)username
                     password:(NSString *)password
                 appendConnID:(BOOL)appendConnID {
    return ish_xnet_configure(port, username.UTF8String, password.UTF8String, appendConnID);
}

+ (int)xnetSetRoutesGeneration:(uint64_t)generation
                          hook:(NSArray<NSString *> *)hook
                        exempt:(NSArray<NSString *> *)exempt
                     selfAddrs:(NSArray<NSString *> *)selfAddrs
                    failClosed:(BOOL)failClosed {
    NSMutableArray *keep = [NSMutableArray array];
    const char **h = xnet_c_strings(hook, keep);
    const char **e = xnet_c_strings(exempt, keep);
    const char **s = xnet_c_strings(selfAddrs, keep);
    // dns_intercept is reserved for UDP (stage 2) and ignored by the kernel.
    int err = ish_xnet_set_routes(generation, h, hook.count, e, exempt.count, false,
                                  s, selfAddrs.count, failClosed);
    free(h);
    free(e);
    free(s);
    return err;
}

+ (int)xnetSetRoutesGeneration:(uint64_t)generation
                          hook:(NSArray<NSString *> *)hook
                        exempt:(NSArray<NSString *> *)exempt
                       udpHook:(NSArray<NSString *> *)udpHook
                     resolvers:(NSArray<NSString *> *)resolvers
                  dnsIntercept:(BOOL)dnsIntercept
                     selfAddrs:(NSArray<NSString *> *)selfAddrs
                    failClosed:(BOOL)failClosed {
    NSMutableArray *keep = [NSMutableArray array];
    struct ish_xnet_routes r = {
        .generation = generation,
        .hook = xnet_c_strings(hook, keep), .hook_count = hook.count,
        .exempt = xnet_c_strings(exempt, keep), .exempt_count = exempt.count,
        .udp_hook = xnet_c_strings(udpHook, keep), .udp_hook_count = udpHook.count,
        .resolvers = xnet_c_strings(resolvers, keep), .resolver_count = resolvers.count,
        .self_addrs = xnet_c_strings(selfAddrs, keep), .self_count = selfAddrs.count,
        .dns_intercept = dnsIntercept,
        .fail_closed = failClosed,
    };
    int err = ish_xnet_set_routes2(&r);
    free((void *) r.hook);
    free((void *) r.exempt);
    free((void *) r.udp_hook);
    free((void *) r.resolvers);
    free((void *) r.self_addrs);
    return err;
}

+ (NSArray<NSString *> *)xnetGuestResolvers {
    NSString *library = MinisLibraryDirectory();
    NSString *path = [library stringByAppendingPathComponent:@"MinisChat/dns/resolv.conf"];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSArray<NSString *> *f = [[raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]
                                  componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (f.count < 2 || ![f[0] isEqualToString:@"nameserver"])
            continue;
        NSString *addr = [f[1] componentsSeparatedByString:@"%"].firstObject;
        if (addr.length > 0 && ![out containsObject:addr])
            [out addObject:addr];
    }
    return out;
}

+ (void)xnetSetEnabled:(BOOL)enabled {
    ish_xnet_set_enabled(enabled);
}

+ (BOOL)xnetEnabled {
    return ish_xnet_enabled();
}

+ (NSDictionary<NSString *, NSNumber *> *)xnetStats {
    struct ish_xnet_stats st;
    memset(&st, 0, sizeof(st));
    ish_xnet_stats(&st);
    return @{
        @"enabled": @(st.enabled), @"configured": @(st.configured), @"supported": @(st.supported),
        @"generation": @(st.generation), @"hook_prefixes": @(st.hook_prefixes),
        @"exempt_prefixes": @(st.exempt_prefixes),
        @"hooked": @(st.hooked), @"pass_no_match": @(st.pass_no_match), @"pass_exempt": @(st.pass_exempt),
        @"pass_local": @(st.pass_local), @"pass_bound": @(st.pass_bound),
        @"pass_entry_down": @(st.pass_entry_down), @"pass_unconfigured": @(st.pass_unconfigured),
        @"refused_closed": @(st.refused_closed),
        @"connected": @(st.connected), @"fail_refused": @(st.fail_refused),
        @"fail_host_unreach": @(st.fail_host_unreach), @"fail_net_unreach": @(st.fail_net_unreach),
        @"fail_timeout": @(st.fail_timeout), @"fail_denied": @(st.fail_denied),
        @"fail_other": @(st.fail_other), @"fail_entry": @(st.fail_entry),
        @"cancelled": @(st.cancelled), @"entry_down_events": @(st.entry_down_events),
        @"pending": @(st.pending),
        @"dns_intercept": @(st.dns_intercept), @"udp_hook_prefixes": @(st.udp_hook_prefixes),
        @"resolvers": @(st.resolvers), @"pass_resolver": @(st.pass_resolver),
        @"dns_tcp_hooked": @(st.dns_tcp_hooked), @"udp_sent": @(st.udp_sent),
        @"udp_dns_sent": @(st.udp_dns_sent), @"udp_received": @(st.udp_received),
        @"udp_dropped": @(st.udp_dropped), @"udp_pass_no_match": @(st.udp_pass_no_match),
        @"udp_pass_exempt": @(st.udp_pass_exempt), @"udp_pass_local": @(st.udp_pass_local),
        @"udp_pass_bound": @(st.udp_pass_bound), @"udp_pass_proxy_route": @(st.udp_pass_proxy_route),
        @"udp_pass_v6only": @(st.udp_pass_v6only), @"udp_pass_entry_down": @(st.udp_pass_entry_down),
        @"udp_refused_closed": @(st.udp_refused_closed), @"udp_too_big": @(st.udp_too_big),
        @"udp_assoc_opened": @(st.udp_assoc_opened), @"udp_assoc_failed": @(st.udp_assoc_failed),
        @"udp_assoc_renewed": @(st.udp_assoc_renewed), @"udp_assoc_active": @(st.udp_assoc_active),
    };
}

+ (NSString *)xnetDescribe {
    char buf[4096];
    ish_xnet_describe(buf, sizeof(buf));
    return [NSString stringWithUTF8String:buf] ?: @"";
}

@end
