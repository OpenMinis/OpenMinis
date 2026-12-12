//
//  ISHKernel.h
//  MinisApp
//
//  Objective-C wrapper for iSH kernel initialization and control
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSNotificationName const ISHProcessExitedNotification;
extern NSNotificationName const ISHTerminalOutputNotification;

typedef void (^ISHOutputCallback)(NSData *data);
typedef void (^ISHCommandCompletionCallback)(NSString *output, NSError * _Nullable error);

@interface ISHKernel : NSObject

/// Shared instance
@property (class, readonly) ISHKernel *shared;

/// Whether the kernel has been booted
@property (nonatomic, readonly) BOOL isBooted;

/// Output callback for terminal output
@property (nonatomic, copy, nullable) ISHOutputCallback outputCallback;

/// Custom environment variables to inject into shell execution.
/// Set before calling executeCommand:. Keys and values are strings.
@property (nonatomic, copy, nullable) NSDictionary<NSString *, NSString *> *customEnvironment;

/// Initialize kernel and mount root filesystem
/// @param rootPath fakefs root directory path (containing data/ and meta.db)
/// @return 0 on success, negative error code on failure
- (int)bootWithRootPath:(NSString *)rootPath;
/// [FEAT-261107-03] What `bootWithRootPath:` returns while the diagnostics
/// switch keeps the shell runtime off.
extern const int ISHKernelBootDisabledByDiagnostics;

/// [T-ios-aojit] AOJIT: run the AOT images linked into the app (libish_aot.a)
/// instead of the gadget engine for the guest modules they cover. On by
/// default (an unset key reads YES; a stored value wins). Persisted under `AOJITEnabledDefaultsKey`; applied before the
/// first guest process at boot, and at once when changed. Only blocks
/// compiled afterwards are affected, i.e. commands started from then on.
+ (BOOL)isAOJITEnabled;
+ (void)setAOJITEnabled:(BOOL)enabled;

/// [FEAT-261107-03] Diagnostics switch "Do Not Start the Shell Runtime"
/// (Settings > Logs > Crash Diagnostics), for an A/B test of whether a crash
/// happens without iSH. Off unless the user turned it on (`diagDisableShellRuntime`
/// in the standard defaults). Read once per run and kept, so turning it on or
/// off takes effect at the next launch; while it is on, `bootWithRootPath:`
/// does nothing and returns `ISHKernelBootDisabledByDiagnostics`.
+ (BOOL)isShellRuntimeDisabledForDiagnostics;
/// The runtime's own report (same text as /proc/ish/jit in the guest): mode,
/// abi, each image (ok / rejected) and blocks / AOT hits per module.
+ (NSString *)aojitStatusReport;

/// Execute a command (starts interactive shell)
/// @param command Command and arguments array, e.g. @[@"/bin/sh", @"-l"]
/// @return 0 on success, negative error code on failure
- (int)executeCommand:(NSArray<NSString *> *)command;

/// Execute a command and wait for completion (detects prompt to know when done)
/// @param commandString Command string to execute
/// @param timeout Timeout in seconds (0 for no timeout)
/// @param completion Completion callback with output or error
- (void)executeCommandAndWait:(NSString *)commandString
                      timeout:(NSTimeInterval)timeout
                   completion:(ISHCommandCompletionCallback)completion;

/// Send input to the terminal
/// @param data Input data (UTF-8 encoded string)
- (void)sendInput:(NSData *)data;

/// Send input string to the terminal
/// @param input Input string
- (void)sendInputString:(NSString *)input;

/// SIGKILL every process in the console shell's session (the shell, its
/// jobs, and anything they started that kept the session). A closed
/// terminal tab uses it so a job that ignores Ctrl+C and the typed `exit`
/// does not keep running unseen. Returns how many processes were signalled.
- (int)killConsoleSession;

/// Set terminal window size
/// @param columns Number of columns (character width)
/// @param rows Number of rows (character height)
- (void)setTerminalSize:(int)columns rows:(int)rows;

/// Bind-mount an external host directory onto a fakefs path.
/// After this call, iSH processes accessing linuxPath will transparently
/// read/write files in hostPath. Parent directories must exist in meta.db.
/// @param linuxPath Absolute path in fakefs (e.g. "/var/minis/offloads")
/// @param hostPath  Absolute path on the iOS host filesystem
/// @return 0 on success, negative error code on failure
- (int)bindMountPath:(NSString *)linuxPath toHostPath:(NSString *)hostPath;

/// Bind-mount an external host directory with an explicit read-only flag.
/// When readOnly=YES, the top-level mount directory in meta.db is written
/// with mode 0555, so iSH's standard access_check rejects any create/unlink/
/// rename/rmdir inside the mount with EACCES. No special fakefs plumbing.
/// @param linuxPath Absolute path in fakefs (e.g. "/var/minis/mounts/Obsidian")
/// @param hostPath  Absolute path on the iOS host filesystem
/// @param readOnly  If YES, the mount is exposed as a read-only directory
/// @return 0 on success, negative error code on failure
- (int)bindMountPath:(NSString *)linuxPath toHostPath:(NSString *)hostPath readOnly:(BOOL)readOnly;

/// Remove a bind mount previously created with bindMountPath:toHostPath:
/// @param linuxPath The path previously passed to bindMountPath:toHostPath:
/// @return 0 on success, negative error code on failure
- (int)bindUnmountPath:(NSString *)linuxPath;

/// Re-read system DNS configuration and update /etc/resolv.conf inside iSH.
/// Call this when the network path changes (e.g. WiFi ↔ cellular switch).
- (void)refreshDns;

@end

/// One change event emitted by the fakefs bind-mount tracker. Mirrors
/// `struct fakefs_change_event` from deps/ish/fs/fake.h.
@interface ISHFakefsChangeEvent : NSObject
@property (nonatomic, readonly) NSString *linuxPath;
@property (nonatomic, readonly) int op;          // 0=write 1=unlink 2=rename 3=truncate
@property (nonatomic, readonly) int64_t timestampNs;
/// Opaque per-thread-group fs_context value captured at record time.
/// 0 if no handler is installed or the caller hasn't tagged its task group.
@property (nonatomic, readonly) uint64_t fsContext;
@end

@interface ISHKernel (FakefsChange)

/// Install a handler for fakefs bind-mount file change events.
///
/// The handler runs on a private serial dispatch queue (not the main
/// thread). It MUST NOT block — copy events off and dispatch to your
/// own queue/actor for processing. Producer side in iSH is non-blocking
/// and bounded; if the handler stalls, ring overflow drops oldest events
/// (visible via fakefsChangeDroppedCount).
///
/// Calling this multiple times replaces the handler. Pass nil to detach.
- (void)installFakefsChangeHandler:(void (^)(NSArray<ISHFakefsChangeEvent *> *batch))handler;

/// Number of events dropped due to ring overflow since boot (diagnostic).
- (uint64_t)fakefsChangeDroppedCount;

@end

#pragma mark - Path translate hook

/// Block-form path translate hook for fakefs. Bridges the C-level
/// fakefs_path_translate_hook_t. Return non-nil host absolute path to
/// override the default g_bind_mounts[] lookup; return nil to fall through.
///
/// `guestPath` is leading-slash normalized. `fsContext` is the opaque u64
/// stamped on the calling thread group — the host assigns its meaning.
///
/// Invoked on the calling iSH worker thread, on the hot fs path. MUST be
/// non-blocking and reentrant. Avoid any work beyond a hash lookup.
typedef NSString * _Nullable (^ISHPathTranslateHandler)(NSString *guestPath,
                                                       uint64_t fsContext);

@interface ISHKernel (PathTranslate)

/// Install a host-side hook consulted for every fakefs path translation
/// (open / stat / readdir / unlink / rename / rmdir / mkdir / native offload).
/// Pass nil to detach. Calling multiple times replaces the handler.
- (void)installPathTranslateHandler:(nullable ISHPathTranslateHandler)handler;

@end

/// Reverse path-translate hook: given a host APFS path, return its guest
/// path. Invoked by realfs_getpath() after F_GETPATH resolves a bind-mount
/// symlink to an out-of-fakefs location; without it, readdir entries under
/// hook-routed paths come back with the wrong path and fail meta.db inode
/// lookup. Return nil to fall through to the default behavior.
typedef NSString * _Nullable (^ISHPathReverseHandler)(NSString *hostPath);

@interface ISHKernel (PathReverse)

/// Install the reverse hook. Pass nil to detach.
- (void)installPathReverseHandler:(nullable ISHPathReverseHandler)handler;

@end

#pragma mark - Scheduler Hook

@interface ISHKernel (Scheduler)

/// Enable adaptive CPU throttle for background execution. Measures
/// actual tick duration and dynamically computes nanosleep to hit the
/// target duty cycle on any device.
/// @param dutyCycle Target CPU fraction (0.0–1.0, e.g. 0.6 = 60% CPU)
- (void)enableCPUThrottleWithDutyCycle:(float)dutyCycle;

/// Disable CPU throttle (foreground mode). The hook stays installed
/// but fast-paths on dutyCycle==0 (single atomic load).
- (void)disableCPUThrottle;

/// [T-ish-bg-cpu-governor] Start the closed-loop background CPU governor
/// : samples process-wide CPU at
/// 4 Hz into a 60s sliding window and dynamically drives the throttle
/// ratio (GREEN full speed / YELLOW proportional / RED hard brake) to keep
/// the window under the iOS background kill budget with margin. Call on
/// didEnterBackground. Idempotent.
- (void)beginBackgroundCPUGovernor;

/// Stop the governor and clear any applied throttle. Call on foreground
/// return. Idempotent.
- (void)endBackgroundCPUGovernor;

/// [T-crash-heartbeat] The governor's latest reading, for the crash
/// heartbeat: `running` (BOOL), `zone` (GREEN/YELLOW/RED), `windowCPU`
/// (CPU-s billed in the last 60 s), `rate` (CPU-s per s over ~1 s) and
/// `secondsInBackground`. Lock-free; values are the last 100 ms tick's.
- (NSDictionary<NSString *, id> *)backgroundCPUGovernorStatus;

/// [T-crash-breadcrumbs] Guest load for the periodic resource sample: live
/// guest processes (-1 when the process table was busy - never waits for it)
/// and guest anonymous memory in bytes. Cheap enough for every 15 s.
- (void)getGuestProcessCount:(int *)processCount anonBytes:(int64_t *)anonBytes;


@end

@interface ISHKernel (FreezeWatch)
/// [T-ish-freeze-watch] Seconds the guest has made no progress while a spawn
/// waited (see kernel/freeze_watch.h), or 0 when it is not frozen. Updated
/// by the [CPUTop] sampler every 10 s; lock-free.
- (NSInteger)guestFrozenForSeconds;

/// [T-ish-freeze-watch] Guest processes created and not yet reaped, from a
/// lock-free kernel counter (no pids_lock, unlike getGuestProcessCount).
- (NSInteger)liveGuestProcessCount;

/// [T-ish-freeze-watch] Host samplers that run on their own queue report
/// each tick here, so the [CPUTop] sampler can say when one has gone silent
/// (a sampler blocked on a kernel lock writes nothing to say so itself).
/// slot: 0 = [PortMonitor]/[ResourceTrack].
+ (void)noteSamplerTick:(NSInteger)slot;

@end

@interface ISHKernel (GuestListeners)
/// [FIX-261020-03] DEBUG fault injection: replace every guest TCP listener's
/// host socket with a dead endpoint, which leaves it the way iOS leaves a
/// socket it reclaimed while the app was suspended (port gone, kqueue says
/// readable, accept fails). The
/// [ListenSpin] backstop / resume rebuild should then restore it. Returns
/// the number of listeners hit, or -1 when the pid table was busy.
- (NSInteger)debugBreakGuestListeners;
@end

/// [T-netfs-host-call] Network mounts: iSH's netfs served by the Go netfs
/// package in Rclone.xcframework. iSH links neither; this category fills
/// iSH's host-callback table (deps/ish/fs/netfs.h) with thin C adapters, on
/// the first mount — nothing is installed for a user without network mounts.
@interface ISHKernel (Netfs)
/// Mount the network mount configured under `mountID` (MinisNetfsConfigure)
/// at `point`, e.g. "/var/minis/mounts/nas". `source` is display-only and is
/// shown in /proc/mounts — never put a credential in it. Returns 0 or a
/// negative errno.
- (int)netfsMountAt:(NSString *)point source:(NSString *)source mountID:(NSString *)mountID;
- (int)netfsUnmountAt:(NSString *)point;
@end

/// [FEAT-261020-07] Transparent forwarding of guest TCP connections to the
/// app's local network entry (deps/ish fs/xnet.h): a guest connect() whose
/// destination is in the hook list is handed to the entry's SOCKS5 port, so
/// programs that ignore proxy variables (ssh, nc, static binaries) follow
/// Settings > Network too. The state is global to the kernel: these may be
/// called from any thread, before or after boot. Off until enabled.
@interface ISHKernel (TransparentNet)
/// The entry; port 0 or a nil password unconfigures (nothing is hooked).
/// With appendConnID each connection authenticates as "<username>~x<id>".
/// Returns 0 or a negative errno.
+ (int)xnetConfigureEntryPort:(uint16_t)port
                     username:(NSString *)username
                     password:(nullable NSString *)password
                 appendConnID:(BOOL)appendConnID;
/// The route snapshot: CIDRs or addresses. Exempt wins over hook. Returns 0,
/// or a negative errno when an entry does not parse (the old one is kept).
+ (int)xnetSetRoutesGeneration:(uint64_t)generation
                          hook:(NSArray<NSString *> *)hook
                        exempt:(NSArray<NSString *> *)exempt
                     selfAddrs:(NSArray<NSString *> *)selfAddrs
                    failClosed:(BOOL)failClosed;
/// [T-xnet-stage2] The full snapshot (ish_xnet_set_routes2): udpHook is what
/// UDP goes through the entry, resolvers the shell's nameservers (their port
/// 53 is DNS: to the entry with dnsIntercept, directly otherwise).
+ (int)xnetSetRoutesGeneration:(uint64_t)generation
                          hook:(NSArray<NSString *> *)hook
                        exempt:(NSArray<NSString *> *)exempt
                       udpHook:(NSArray<NSString *> *)udpHook
                     resolvers:(NSArray<NSString *> *)resolvers
                  dnsIntercept:(BOOL)dnsIntercept
                     selfAddrs:(NSArray<NSString *> *)selfAddrs
                    failClosed:(BOOL)failClosed;
/// The nameservers of the shell's /etc/resolv.conf (the host file it is
/// bound to), in order; scope suffixes ("%en0") removed.
+ (NSArray<NSString *> *)xnetGuestResolvers;
+ (void)xnetSetEnabled:(BOOL)enabled;
+ (BOOL)xnetEnabled;
/// ish_xnet_stats as numbers (booleans as 0/1). No addresses, no secrets.
+ (NSDictionary<NSString *, NSNumber *> *)xnetStats;
/// The same as "key value" lines (/proc/ish/xnet).
+ (NSString *)xnetDescribe;
@end

#if TARGET_OS_OSX
/// [FEAT-261027-17] Whether guest code runs in the Hypervisor.framework VM
/// (iSH for Mac) rather than the JIT. Decided by the boot's first exec; false
/// before the boot settles it, with an older libish, with ISH_HVF=0 /
/// -ISHForceJIT, or without the com.apple.security.hypervisor entitlement.
bool ISHEngineIsVM(void);
#endif

NS_ASSUME_NONNULL_END
