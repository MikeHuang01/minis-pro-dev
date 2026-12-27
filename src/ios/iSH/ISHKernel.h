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

/// YES when a debugger (StikDebug / the built-in StikJIT helper) is attached
/// and servicing the breakpoint JIT protocol. Safe to call when none is: the
/// unserviced trap is stepped over and reported as NO.
+ (BOOL)jitDebuggerAttached;

/// [T-trollstore-jit] YES when this process can map executable memory by
/// itself — a TrollStore or jailbreak install signed with `dynamic-codesigning`
/// below iOS 26. That is the route libish's own dual mapping takes when no
/// debugger handed it a region, so YES means JIT works without StikDebug.
/// Probed once (a 1 MiB map plus a two-instruction self-test) and cached.
+ (BOOL)jitSelfMapAvailable;

/// [T-jit-husk-parity] Tell the allocator whether StikDebug is installed, i.e.
/// whether an attached debugger will answer JIT trap requests. Without it no
/// `brk` is issued: a debugger that does not service one freezes the app.
+ (void)setJITTrapServicerExpected:(BOOL)expected;

/// [T-jit-husk-parity] YES once a JIT region was installed (or, below iOS 26,
/// self-mapping was confirmed) in this process.
+ (BOOL)jitRegionClaimed;

/// Install a prepared executable region into libish, if the user enabled JIT
/// (`agent.linux.acceleration.mode == "jit"`) and a route exists. On the
/// self-map route (pre-iOS 26) it sets libish's code-region size from
/// `agent.jit.regionMB` (16...256 MB, default 192) before the first translation;
/// on the debugger route it passes the same size to the allocator. Called from
/// boot, before the first translated block. NO means "run gadgets", never an
/// error state.
+ (BOOL)installJITRegionIfEnabled;
/// [T-ios-aojit] AOJIT: run the AOT images linked into the app (libish_aot.a)
/// instead of the gadget engine for the guest modules they cover. On by
/// default (an unset key reads YES; a stored value wins). Persisted under `AOJITEnabledDefaultsKey`; applied before the
/// first guest process at boot, and at once when changed. Only blocks
/// compiled afterwards are affected, i.e. commands started from then on.
+ (BOOL)isAOJITEnabled;
+ (void)setAOJITEnabled:(BOOL)enabled;
/// The runtime's own report (same text as /proc/ish/jit in the guest): mode,
/// abi, each image (ok / rejected) and blocks / AOT hits per module.
+ (NSString *)aojitStatusReport;
/// Runtime JIT report (same text as /proc/ish/jit): mode, real code-region
/// used/capacity (and the full marker), and AOT image state. Safe off-main.
+ (NSString *)jitRuntimeStatusReport;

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
/// (see docs/internal/ish-bg-cpu-governor-design.md): samples process-wide CPU at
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

/// [T-crash-breadcrumbs] Legacy guest task-slot count for diagnostics (-1 when
/// the process table was busy - never waits for it), and guest anonymous memory
/// in bytes. Counts every occupied pid slot, including zombies and threads.
- (void)getGuestProcessCount:(int *)processCount anonBytes:(int64_t *)anonBytes;

/// [T-ish-guest-task-breakdown] One non-blocking walk of the process table:
/// active = live thread-group leaders, zombies = unreaped zombie leaders,
/// others = remaining task slots (guest threads, or leaders mid-exit).
/// Each count is -1 when the table is busy, 0 when not booted. `gp` from the
/// legacy method is active + zombies + others. Keeps `anonBytes` as before.
- (void)getGuestProcessBreakdown:(int *)activeProcesses
                          zombies:(int *)zombieProcesses
                           others:(int *)otherTasks
                        anonBytes:(int64_t *)anonBytes;

@end

/// [FEAT-261020-07] Transparent forwarding of guest TCP/UDP connections and
/// DNS through the app's local network entry (deps/ish fs/xnet.h). Guest
/// connect()/sendto() destinations in the hook list are handed to the entry's
/// SOCKS5/HTTP relay so programs that ignore proxy variables (ssh, nc, static
/// binaries) follow Settings › Network too. State is global to the kernel and
/// safe to call from any thread before or after boot. Off until enabled.
@interface ISHKernel (TransparentNet)
+ (int)xnetConfigureEntryPort:(uint16_t)port
                     username:(NSString *)username
                     password:(nullable NSString *)password
                 appendConnID:(BOOL)appendConnID;
+ (int)xnetSetRoutesGeneration:(uint64_t)generation
                          hook:(NSArray<NSString *> *)hook
                        exempt:(NSArray<NSString *> *)exempt
                     selfAddrs:(NSArray<NSString *> *)selfAddrs
                    failClosed:(BOOL)failClosed;
+ (int)xnetSetRoutesGeneration:(uint64_t)generation
                          hook:(NSArray<NSString *> *)hook
                        exempt:(NSArray<NSString *> *)exempt
                       udpHook:(NSArray<NSString *> *)udpHook
                     resolvers:(NSArray<NSString *> *)resolvers
                  dnsIntercept:(BOOL)dnsIntercept
                     selfAddrs:(NSArray<NSString *> *)selfAddrs
                    failClosed:(BOOL)failClosed;
+ (NSArray<NSString *> *)xnetGuestResolvers;
+ (void)xnetSetEnabled:(BOOL)enabled;
+ (BOOL)xnetEnabled;
+ (NSDictionary<NSString *, NSNumber *> *)xnetStats;
+ (NSString *)xnetDescribe;
@end

NS_ASSUME_NONNULL_END
