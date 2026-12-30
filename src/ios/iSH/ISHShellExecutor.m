//
//  ISHShellExecutor.m
//  MinisApp
//
//  Shell execution implementation with line-by-line output and process completion
//

#import "ISHShellExecutor.h"
#import "ISHKernel.h"

#include <poll.h>
#include <math.h>
#include <libkern/OSAtomic.h>
#include "ish/kernel/init.h"
#include "ish/kernel/calls.h"
#include "ish/kernel/task.h"
#include "ish/kernel/signal.h"
#include "ish/kernel/fs.h"
#include "ish/fs/devices.h"
#include "ish/fs/real.h"

#pragma mark - R20 Bounded Output Ring (S03)

@interface ISHOutputRing : NSObject
- (instancetype)initWithHeadBytes:(NSUInteger)headBytes tailBytes:(NSUInteger)tailBytes;
- (void)appendBytes:(const void *)bytes length:(NSUInteger)length;
@property (nonatomic, readonly) uint64_t bytesTotal;
@property (nonatomic, readonly) uint64_t bytesOmitted;
- (NSString *)outputText;
@end

@implementation ISHOutputRing {
    NSLock *_lock;
    NSMutableData *_head;
    NSMutableData *_tail;
    NSUInteger _headLimit;
    NSUInteger _tailLimit;
    uint64_t _total;
    uint64_t _dropped;
}

- (instancetype)initWithHeadBytes:(NSUInteger)headBytes tailBytes:(NSUInteger)tailBytes {
    if ((self = [super init])) {
        _lock = [[NSLock alloc] init];
        _headLimit = headBytes;
        _tailLimit = tailBytes;
        _head = [NSMutableData dataWithCapacity:MIN(headBytes, (NSUInteger)(64 * 1024))];
        _tail = [NSMutableData dataWithCapacity:MIN(tailBytes, (NSUInteger)(192 * 1024))];
    }
    return self;
}

- (void)appendBytes:(const void *)bytes length:(NSUInteger)length {
    if (bytes == NULL || length == 0) return;
    NSData *chunk = [NSData dataWithBytes:bytes length:length];
    [_lock lock];
    _total += (uint64_t)length;
    NSUInteger offset = 0;
    if (_head.length < _headLimit) {
        NSUInteger take = MIN(length, _headLimit - _head.length);
        [_head appendBytes:chunk.bytes length:take];
        offset = take;
    }
    if (offset < length) {
        NSData *remaining = offset == 0 ? chunk : [chunk subdataWithRange:NSMakeRange(offset, length - offset)];
        if (_tailLimit == 0) {
            _dropped += remaining.length;
        } else {
            [_tail appendData:remaining];
            if (_tail.length > _tailLimit) {
                NSUInteger overflow = _tail.length - _tailLimit;
                [_tail replaceBytesInRange:NSMakeRange(0, overflow) withBytes:NULL length:0];
                _dropped += (uint64_t)overflow;
            }
        }
    }
    [_lock unlock];
}

- (uint64_t)bytesTotal { [_lock lock]; uint64_t v = _total; [_lock unlock]; return v; }
- (uint64_t)bytesOmitted { [_lock lock]; uint64_t v = _dropped; [_lock unlock]; return v; }

- (NSString *)outputText {
    [_lock lock];
    NSData *headCopy = [_head copy];
    NSData *tailCopy = [_tail copy];
    uint64_t omitted = _dropped;
    uint64_t total = _total;
    [_lock unlock];
    NSString *head = [[NSString alloc] initWithData:headCopy encoding:NSUTF8StringEncoding];
    NSString *tail = [[NSString alloc] initWithData:tailCopy encoding:NSUTF8StringEncoding];
    if (head == nil) head = [[NSString alloc] initWithData:headCopy encoding:NSISOLatin1StringEncoding] ?: @"";
    if (tail == nil) tail = [[NSString alloc] initWithData:tailCopy encoding:NSISOLatin1StringEncoding] ?: @"";
    if (omitted == 0) return [head stringByAppendingString:tail];
    NSString *marker = [NSString stringWithFormat:@"\n…[output truncated: %llu bytes omitted; total %llu bytes]…\n",
                        omitted, total];
    return [NSString stringWithFormat:@"%@%@%@", head, marker, tail];
}
@end

#pragma mark - Leak Guard Tunables

/// Hard cap on how long a single reader thread may live.
///
/// Not a command timeout — callers set their own, and this is far above any of
/// them. It only bounds the damage from a reader that never observed the
/// signal to stop, so a stranded thread cannot hold a concurrent-queue slot
/// for the life of the process.
static const NSTimeInterval ISHShellExecutorReaderMaxLifetime = 3600.0; // 1h

/// How often the stale-context sweeper runs.
static const NSTimeInterval ISHShellExecutorSweepInterval = 60.0;

/// How long past its last sign of life a context may sit in _activeExecutions
/// before the sweeper reclaims it. Must comfortably exceed the longest command
/// anyone runs, because the sweeper cannot distinguish "still working" from
/// "stranded" — it only sees an entry that has been there a long time.
static const NSTimeInterval ISHShellExecutorStaleContextAge = 7200.0; // 2h

#pragma mark - Result Implementation

@interface ISHShellExecutionResult ()
@property (nonatomic, readwrite) int exitCode;
@property (nonatomic, readwrite) int pid;
@property (nonatomic, readwrite) ISHShellExecutorError error;
@property (nonatomic, readwrite, copy) NSString *output;
@property (nonatomic, readwrite, copy) NSString *errorOutput;
@property (nonatomic, readwrite) NSTimeInterval duration;
@end

@implementation ISHShellExecutionResult
@end

#pragma mark - Execution Context

@interface ISHShellExecutionContext : NSObject {
    int _stdoutPipe[2];
    int _stderrPipe[2];
    /// Reader count. A plain int32 driven by OSAtomic rather than an `atomic`
    /// property: `self.liveReaders--` on an atomic property is still a
    /// read-modify-write with a gap between the load and the store, so two
    /// readers finishing at once can both read N and both store N-1. Losing a
    /// decrement leaves the count permanently above zero and the pipes never
    /// close; losing it the other way closes them while a reader still polls.
    int32_t _liveReaders;
}
@property (nonatomic) int guestPid;
@property (nonatomic) NSDate *startTime;
@property (nonatomic, copy) ISHShellLineCallback lineCallback;
/// `\r`-terminated progress segments. nil = old behaviour (no partials).
@property (nonatomic, copy) ISHShellPartialCallback partialCallback;
/// Last time a partial was dispatched, for ISHShellPartialDispatchInterval.
@property (nonatomic) NSTimeInterval lastPartialDispatch;
/// Coalescing state: only the newest partial matters, so a burst of updates
/// collapses into one main-queue delivery per interval.
@property (nonatomic, copy) NSString *pendingPartial;
@property (nonatomic) BOOL pendingPartialIsStdErr;
@property (nonatomic) BOOL partialScheduled;
@property (nonatomic, copy) ISHShellCompletionCallback completion;
/// R20 S03: both readers share one hard-bounded job output sink. The old
/// NSMutableStrings were unbounded and grew for every line/CR fragment.
@property (nonatomic, strong) ISHOutputRing *outputRing;
/// EOF bookkeeping for S04: exit is recorded by the kernel notification, but
/// finalization waits for BOTH pipe readers to reach EOF (or the bounded
/// post-exit drain deadline), never an unconditional 200 ms timer.
@property (atomic) BOOL stdoutEOF;
@property (atomic) BOOL stderrEOF;
@property (atomic) BOOL didSchedulePostExitDrain;
@property (nonatomic) dispatch_semaphore_t waitSemaphore;
@property (nonatomic) ISHShellExecutionResult *result;
@property (atomic) BOOL isCompleted;
/// Readers still running for this context. Incremented before each reader is
/// dispatched and decremented as it returns, so `cleanup` can tell whether the
/// pipe fds are still being polled. Mutated only via retainReader/releaseReader.
@property (readonly) int32_t liveReaders;
- (void)retainReader;
/// Returns the count remaining after this reader leaves.
- (int32_t)releaseReader;
/// Set once the run has been finalised (by exit OR by timeout), so the two
/// paths cannot both finalise the same context. See +finalizeContext:.
@property (atomic) BOOL didFinalize;

- (int *)stdoutPipe;
- (int *)stderrPipe;
- (BOOL)closePipesIfNoReaders;

@end

@implementation ISHShellExecutionContext

- (int *)stdoutPipe {
    return _stdoutPipe;
}

- (int *)stderrPipe {
    return _stderrPipe;
}

- (instancetype)init {
    if (self = [super init]) {
        _outputRing = [[ISHOutputRing alloc] initWithHeadBytes:64 * 1024
                                                     tailBytes:192 * 1024];
        _stdoutPipe[0] = -1;
        _stdoutPipe[1] = -1;
        _stderrPipe[0] = -1;
        _stderrPipe[1] = -1;
        _result = [[ISHShellExecutionResult alloc] init];
        _result.error = ISHShellExecutorErrorNone;
    }
    return self;
}

/// Close the pipe fds, but ONLY once no reader thread is still polling them.
/// Returns YES if the fds were closed (or were already closed).
///
/// Closing an fd that another thread is blocked in poll() on is a
/// use-after-free of the descriptor number: poll does not fail, the number is
/// immediately reusable, and the next pipe()/open() in the process hands the
/// same number to someone else — after which this reader is reading a
/// DIFFERENT command's pipe and appending that output to this command's
/// buffer. So the close is gated on the reader count reaching zero; readers
/// are told to stop by `isCompleted`, and whoever observes the last one leave
/// performs the close.
///
/// The fd array is guarded by @synchronized(self) because the closing thread
/// and the last reader can reach here at the same time; without it both can
/// see a non-negative fd and close it twice, and a double close is just as
/// dangerous as an early one (it can close an unrelated, freshly-recycled fd).
- (int32_t)liveReaders {
    return OSAtomicAdd32(0, &_liveReaders);   // atomic load
}

- (void)retainReader {
    OSAtomicIncrement32(&_liveReaders);
}

- (int32_t)releaseReader {
    return OSAtomicDecrement32(&_liveReaders);
}

- (BOOL)closePipesIfNoReaders {
    if (self.liveReaders > 0) return NO;
    @synchronized(self) {
        if (_stdoutPipe[0] >= 0) close(_stdoutPipe[0]);
        if (_stdoutPipe[1] >= 0) close(_stdoutPipe[1]);
        if (_stderrPipe[0] >= 0) close(_stderrPipe[0]);
        if (_stderrPipe[1] >= 0) close(_stderrPipe[1]);
        _stdoutPipe[0] = _stdoutPipe[1] = -1;
        _stderrPipe[0] = _stderrPipe[1] = -1;
    }
    return YES;
}

/// Ask readers to stop, then close if they already have.
///
/// Kept as `cleanup` because existing call sites use it, but note the two
/// distinct cases: on the failure paths in the launch routine no reader has
/// been started yet (liveReaders == 0), so this closes immediately, which is
/// what those paths need. Once readers are running the close is deferred to
/// whichever reader exits last.
- (void)cleanup {
    self.isCompleted = YES;
    [self closePipesIfNoReaders];
}

- (void)dealloc {
    // Last resort. If a reader were somehow still running, `self` could not be
    // deallocating — the reader block retains the context — so by definition
    // liveReaders is 0 here and closing is safe.
    [self closePipesIfNoReaders];
}

@end

#pragma mark - Executor Implementation

@implementation ISHShellExecutor

static NSMutableDictionary<NSNumber *, ISHShellExecutionContext *> *_activeExecutions;
static dispatch_queue_t _readerQueue;
static dispatch_once_t _onceToken;
static dispatch_source_t _sweepTimer;

/// Live reader threads across all executions. The leak this file exists to
/// prevent shows up here as a number that only ever goes up: each stranded
/// command pins two readers on a DISPATCH_QUEUE_CONCURRENT queue, and once
/// GCD's worker pool is exhausted no new command can run at all.
static int32_t _globalLiveReaders = 0;
/// How many contexts the sweeper has had to reclaim. Non-zero means a run
/// finished without either the exit notification or the timeout path
/// finalising it — i.e. a bug upstream of the sweeper, worth seeing in logs.
static int32_t _sweptContexts = 0;

+ (void)initialize {
    if (self == [ISHShellExecutor class]) {
        _activeExecutions = [NSMutableDictionary dictionary];
        dispatch_once(&_onceToken, ^{
            _readerQueue = dispatch_queue_create("com.ish.shellexecutor.reader",
                                                 DISPATCH_QUEUE_CONCURRENT);
        });

        // Register for process exit notifications
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(processDidExit:)
                                                     name:ISHProcessExitedNotification
                                                   object:nil];

        [self startStaleContextSweeper];
    }
}

#pragma mark - Stale Context Sweeper

/// Periodically reclaim contexts that were never finalised.
///
/// The timeout path and the exit notification between them should finalise
/// every run, so in a correct build this never fires. It is here because the
/// failure it guards against is not proportionate: one missed teardown pins
/// two reader threads for the life of the process, and enough of them make the
/// app unable to run any command until the device is restarted. A periodic
/// check is cheap; that outcome is not.
///
/// Anything it reclaims is a bug upstream, so it logs at a level meant to be
/// noticed rather than cleaning up quietly.
+ (void)startStaleContextSweeper {
    _sweepTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                         dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(_sweepTimer,
                              dispatch_time(DISPATCH_TIME_NOW,
                                            (int64_t)(ISHShellExecutorSweepInterval * NSEC_PER_SEC)),
                              (uint64_t)(ISHShellExecutorSweepInterval * NSEC_PER_SEC),
                              (uint64_t)(5 * NSEC_PER_SEC));   // generous leeway: not time-critical
    dispatch_source_set_event_handler(_sweepTimer, ^{
        [self sweepStaleContexts];
    });
    dispatch_resume(_sweepTimer);
}

+ (void)sweepStaleContexts {
    NSMutableArray<ISHShellExecutionContext *> *stale = [NSMutableArray array];

    // Collect under the lock, finalise outside it. finalizeContext: invokes
    // the caller's completion block, and running arbitrary caller code while
    // holding the registry lock is how a deadlock gets introduced — that block
    // is free to start another command.
    @synchronized(_activeExecutions) {
        for (NSNumber *key in _activeExecutions) {
            ISHShellExecutionContext *ctx = _activeExecutions[key];
            NSTimeInterval age = -[ctx.startTime timeIntervalSinceNow];
            if (age > ISHShellExecutorStaleContextAge) {
                [stale addObject:ctx];
            }
        }
    }

    if (stale.count == 0) return;

    NSLog(@"ISHShellExecutor[sweep]: reclaiming %lu stale context(s) — these should "
          @"have been finalised by exit or timeout; liveReaders=%d",
          (unsigned long)stale.count, _globalLiveReaders);

    for (ISHShellExecutionContext *ctx in stale) {
        NSLog(@"ISHShellExecutor[sweep]: pid=%d age=%.0fs isCompleted=%d readers=%d",
              ctx.guestPid, -[ctx.startTime timeIntervalSinceNow],
              ctx.isCompleted, ctx.liveReaders);
        OSAtomicIncrement32(&_sweptContexts);
        [self finalizeContext:ctx exitCode:-1 error:ISHShellExecutorErrorTimeout];
    }
}

/// Reader/leak counters, for diagnosing this class of problem from a log.
+ (NSString *)leakGuardStatus {
    NSUInteger active;
    @synchronized(_activeExecutions) { active = _activeExecutions.count; }
    return [NSString stringWithFormat:
            @"activeExecutions=%lu liveReaders=%d sweptContexts=%d",
            (unsigned long)active, _globalLiveReaders, _sweptContexts];
}

#pragma mark - Public API

+ (int)executeCommand:(NSString *)command
         lineCallback:(ISHShellLineCallback)lineCallback
           completion:(ISHShellCompletionCallback)completion {
    // [T-heredoc-trailing-newline] busybox ash's heredoc parser needs a newline
    // after the terminator line to confirm the here-doc is closed. When the
    // command string ends exactly at the terminator with no trailing "\n"
    // (e.g. `python3 <<'EOF'\n…\nEOF`), ash keeps waiting for the terminator,
    // hits end-of-input, and fails with `unexpected end of file (expecting ")")`
    // — a 100% deterministic failure for any heredoc-terminated command.
    // Appending a newline is harmless for every other command (a trailing blank
    // line is a no-op in sh) and fixes the heredoc case. Applies to ALL
    // shell_execute commands since they all funnel through here.
    NSString *normalized = [command hasSuffix:@"\n"] ? command : [command stringByAppendingString:@"\n"];
    return [self executeExecutable:@"/bin/sh"
                         arguments:@[@"-c", normalized]
                       environment:nil
                      lineCallback:lineCallback
                        completion:completion];
}

+ (int)executeExecutable:(NSString *)executable
               arguments:(NSArray<NSString *> *)arguments
             environment:(NSDictionary<NSString *, NSString *> *)environment
            lineCallback:(ISHShellLineCallback)lineCallback
              completion:(ISHShellCompletionCallback)completion {
    return [self executeExecutable:executable
                         arguments:arguments
                       environment:environment
                         stdinData:nil
                      lineCallback:lineCallback
                        completion:completion];
}

+ (int)executeExecutable:(NSString *)executable
               arguments:(NSArray<NSString *> *)arguments
             environment:(NSDictionary<NSString *, NSString *> *)environment
               stdinData:(NSData *)stdinData
            lineCallback:(ISHShellLineCallback)lineCallback
              completion:(ISHShellCompletionCallback)completion {
    return [self executeExecutable:executable
                         arguments:arguments
                       environment:environment
                         stdinData:stdinData
                         fsContext:0
                      lineCallback:lineCallback
                        completion:completion];
}

+ (int)executeExecutable:(NSString *)executable
               arguments:(NSArray<NSString *> *)arguments
             environment:(NSDictionary<NSString *, NSString *> *)environment
               stdinData:(NSData *)stdinData
               fsContext:(uint64_t)fsContext
            lineCallback:(ISHShellLineCallback)lineCallback
              completion:(ISHShellCompletionCallback)completion {
    return [self executeExecutable:executable
                         arguments:arguments
                       environment:environment
                         stdinData:stdinData
                         fsContext:fsContext
                      lineCallback:lineCallback
                   partialCallback:nil
                        completion:completion];
}

+ (int)executeExecutable:(NSString *)executable
               arguments:(NSArray<NSString *> *)arguments
             environment:(NSDictionary<NSString *, NSString *> *)environment
               stdinData:(NSData *)stdinData
               fsContext:(uint64_t)fsContext
            lineCallback:(ISHShellLineCallback)lineCallback
         partialCallback:(ISHShellPartialCallback)partialCallback
              completion:(ISHShellCompletionCallback)completion {

    // Bail out if the iSH kernel hasn't booted yet. become_new_init_child()
    // calls pid_get_task(1) and then assert(init != NULL); on a non-booted
    // kernel that assert fires and the process crashes (seen as a SIGABRT
    // from __assert_rtn on a Caulk concurrent queue). Returning an error
    // lets the caller surface the condition instead of taking down the app.
    if (!ISHKernel.shared.isBooted) {
        NSLog(@"ISHShellExecutor: kernel not booted — refusing to execute %@", executable);
        return ISHShellExecutorErrorProcessCreationFailed;
    }

    ISHShellExecutionContext *ctx = [[ISHShellExecutionContext alloc] init];
    ctx.lineCallback = lineCallback;
    ctx.partialCallback = partialCallback;
    ctx.completion = completion;
    ctx.startTime = [NSDate date];

    // Create pipes for stdout and stderr
    if (pipe([ctx stdoutPipe]) < 0 || pipe([ctx stderrPipe]) < 0) {
        NSLog(@"ISHShellExecutor: pipe() failed: %s", strerror(errno));
        [ctx cleanup];
        return ISHShellExecutorErrorProcessCreationFailed;
    }

    // Set read ends to non-blocking
    fcntl([ctx stdoutPipe][0], F_SETFL, O_NONBLOCK);
    fcntl([ctx stderrPipe][0], F_SETFL, O_NONBLOCK);

    struct task *saved_current = current;

    // Create new process
    int err = become_new_init_child();
    if (err < 0) {
        current = saved_current;
        [ctx cleanup];
        NSLog(@"ISHShellExecutor: become_new_init_child failed: %d", err);
        return ISHShellExecutorErrorProcessCreationFailed;
    }

    struct task *task = current;

    // Stamp the new task group with the caller-provided fs_context so the
    // fakefs path-translate hook can route this task's file operations
    // independently of other concurrently-running task groups. Inherited
    // verbatim by any process this task fork()s.
    if (fsContext != 0 && task->group != NULL) {
        task->group->fs_context = fsContext;
    }

    // Setup stdin: pipe if stdinData provided, /dev/null otherwise
    int stdinPipe[2] = {-1, -1};
    if (stdinData) {
        if (pipe(stdinPipe) < 0) {
            NSLog(@"ISHShellExecutor[stdin]: pipe() failed: %s", strerror(errno));
            current = saved_current;
            [ctx cleanup];
            return ISHShellExecutorErrorProcessCreationFailed;
        }
        NSLog(@"ISHShellExecutor[stdin]: pipe created (read=%d, write=%d), stdinData=%lu bytes",
              stdinPipe[0], stdinPipe[1], (unsigned long)stdinData.length);
    } else {
        NSLog(@"ISHShellExecutor[stdin]: no stdinData, will use /dev/null");
    }
    struct fd *stdin_fd = adhoc_fd_create(&realfs_fdops);
    if (stdin_fd) {
        int real_fd = stdinData ? dup(stdinPipe[0]) : open("/dev/null", O_RDONLY);
        if (real_fd < 0) {
            NSLog(@"ISHShellExecutor[stdin]: fd creation failed: %s", strerror(errno));
            if (stdinData) { close(stdinPipe[0]); close(stdinPipe[1]); }
            current = saved_current;
            [ctx cleanup];
            return ISHShellExecutorErrorProcessCreationFailed;
        }
        stdin_fd->real_fd = real_fd;
        NSLog(@"ISHShellExecutor[stdin]: fd0 real_fd=%d (source=%s)", stdin_fd->real_fd, stdinData ? "pipe" : "/dev/null");
        task->files->files[0] = stdin_fd;
    }
    if (stdinData) {
        close(stdinPipe[0]);
        stdinPipe[0] = -1;
    }

    // Setup stdout to pipe
    struct fd *stdout_fd = adhoc_fd_create(&realfs_fdops);
    if (stdout_fd) {
        int real_fd = dup([ctx stdoutPipe][1]);
        if (real_fd < 0) {
            NSLog(@"ISHShellExecutor[stdout]: dup() failed: %s", strerror(errno));
            current = saved_current;
            [ctx cleanup];
            return ISHShellExecutorErrorProcessCreationFailed;
        }
        stdout_fd->real_fd = real_fd;
        task->files->files[1] = stdout_fd;
    }

    // Setup stderr to pipe
    struct fd *stderr_fd = adhoc_fd_create(&realfs_fdops);
    if (stderr_fd) {
        int real_fd = dup([ctx stderrPipe][1]);
        if (real_fd < 0) {
            NSLog(@"ISHShellExecutor[stderr]: dup() failed: %s", strerror(errno));
            current = saved_current;
            [ctx cleanup];
            return ISHShellExecutorErrorProcessCreationFailed;
        }
        stderr_fd->real_fd = real_fd;
        task->files->files[2] = stderr_fd;
    }

    // Close write ends in parent
    close([ctx stdoutPipe][1]);
    close([ctx stderrPipe][1]);
    [ctx stdoutPipe][1] = -1;
    [ctx stderrPipe][1] = -1;

    // Detect if we're launching node
    const char *exec_path = executable.UTF8String;
    const char *base = strrchr(exec_path, '/');
    base = base ? base + 1 : exec_path;
    bool is_node = (strcmp(base, "node") == 0);

    // Build argv (NUL-separated string). node gets NO V8 flags from here: the
    // ish kernel adds the right ones on every exec of node (its default mode,
    // or the jitless fallback when ISH_NODE_MODE=jitless). A --jitless /
    // --no-expose-wasm from the app would push node into that fallback, which
    // halves the node AOT image's hit rate and drops WebAssembly.
    char argv_buf[16384];
    size_t pos = 0;
    int exec_argc = 0;

    if (is_node) {
        // Copy argv[0] (executable)
        size_t len = strlen(exec_path) + 1;
        memcpy(argv_buf + pos, exec_path, len);
        pos += len;
        exec_argc++;
        // Copy remaining arguments
        for (NSString *arg in arguments) {
            const char *str = arg.UTF8String;
            len = strlen(str) + 1;
            if (pos + len >= sizeof(argv_buf) - 1) break;
            memcpy(argv_buf + pos, str, len);
            pos += len;
            exec_argc++;
        }
    } else {
        NSMutableArray<NSString *> *fullArgs = [NSMutableArray arrayWithObject:executable];
        if (arguments) {
            [fullArgs addObjectsFromArray:arguments];
        }
        for (NSString *arg in fullArgs) {
            const char *str = arg.UTF8String;
            size_t len = strlen(str) + 1;
            if (pos + len >= sizeof(argv_buf) - 1) {
                current = saved_current;
                [ctx cleanup];
                NSLog(@"ISHShellExecutor: argv too long");
                return ISHShellExecutorErrorExecFailed;
            }
            memcpy(argv_buf + pos, str, len);
            pos += len;
            exec_argc++;
        }
    }
    argv_buf[pos] = '\0'; // double-NUL terminate

    // Build envp as a C buffer (NUL-separated, double-NUL terminated)
    // NSString truncates at first NUL so we must use a raw C buffer
    char envp_buf[8192];
    size_t envp_pos = 0;

#define ENVP_APPEND(s) do { \
    const char *_s = (s); \
    size_t _len = strlen(_s) + 1; \
    if (envp_pos + _len < sizeof(envp_buf) - 256) { \
        memcpy(envp_buf + envp_pos, _s, _len); \
        envp_pos += _len; \
    } \
} while(0)

    ENVP_APPEND("TERM=xterm-256color");
    ENVP_APPEND("HOME=/root");
    ENVP_APPEND("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/opt/bin");
    ENVP_APPEND("LANG=C.UTF-8");
    ENVP_APPEND("CHARSET=UTF-8");
    ENVP_APPEND("ENV=/etc/profile");
    ENVP_APPEND("OPENSSL_armcap=0");
    // Route browser-opening calls through the in-app WebKit preview.
    // Python's stdlib `webbrowser` module honours $BROWSER before probing
    // $DISPLAY, so setting it here lets `python -c "import webbrowser;
    // webbrowser.open(...)"` and similar non-login shell invocations reach
    // /usr/local/bin/minis-open which emits an OSC marker parsed by the host.
    ENVP_APPEND("BROWSER=/usr/local/bin/minis-open");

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
        ENVP_APPEND(tzEnv.UTF8String);
    }

    // Runtime compatibility env vars (matches xX_main_Xx.h / kernel/exec.c)
    ENVP_APPEND("GODEBUG=asyncpreemptoff=1");
    ENVP_APPEND("GOMAXPROCS=2");
    ENVP_APPEND("NO_COLOR=1");
    ENVP_APPEND("PYTHONMALLOC=malloc");
    ENVP_APPEND("PYTHONDONTWRITEBYTECODE=1");

    // Node-specific: LD_PRELOAD for zero_free.so
    if (is_node) {
        ENVP_APPEND("LD_PRELOAD=/lib/zero_free.so");
    }

    // Custom environment
    if (environment) {
        for (NSString *key in environment) {
            NSString *entry = [NSString stringWithFormat:@"%@=%@", key, environment[key]];
            ENVP_APPEND(entry.UTF8String);
        }
    }
    envp_buf[envp_pos] = '\0'; // double-NUL terminate

#undef ENVP_APPEND

    const char *envp = envp_buf;

    // Execute
    err = do_execve(exec_path, exec_argc, argv_buf, envp);
    if (err < 0) {
        current = saved_current;
        [ctx cleanup];
        NSLog(@"ISHShellExecutor: do_execve failed: %d", err);
        return ISHShellExecutorErrorExecFailed;
    }

    // Get guest PID and start task
    ctx.guestPid = task->pid;
    ctx.result.pid = ctx.guestPid;
    int startErr = task_start(task);
    if (startErr != 0) {
        // R20 S04: task_start returns a positive errno, never -1. The parent's
        // setup ends here; an unstarted task cannot be registered as a live job.
        // Preserve existing launch settings, and report the documented failure.
        current = saved_current;
        [ctx cleanup];
        NSLog(@"ISHShellExecutor: task_start failed: %d", startErr);
        return ISHShellExecutorErrorProcessCreationFailed;
    }
    current = saved_current;

    // Register context
    @synchronized(_activeExecutions) {
        _activeExecutions[@(ctx.guestPid)] = ctx;
    }

    // Write stdinData to pipe in background, then close write end
    if (stdinData && stdinPipe[1] >= 0) {
        NSData *dataToWrite = [stdinData copy];
        int writeFd = stdinPipe[1];
        stdinPipe[1] = -1; // ownership transferred
        int guestPid = ctx.guestPid;
        NSLog(@"ISHShellExecutor[stdin]: scheduling stdinData write (%lu bytes) to fd=%d for pid=%d",
              (unsigned long)dataToWrite.length, writeFd, guestPid);
        dispatch_async(_readerQueue, ^{
            const uint8_t *bytes = dataToWrite.bytes;
            size_t remaining = dataToWrite.length;
            size_t totalWritten = 0;
            while (remaining > 0) {
                ssize_t written = write(writeFd, bytes, remaining);
                if (written <= 0) {
                    NSLog(@"ISHShellExecutor[stdin]: write returned %zd (errno=%d) for pid=%d, stopping", written, errno, guestPid);
                    break;
                }
                bytes += written;
                remaining -= written;
                totalWritten += written;
            }
            close(writeFd);
            NSLog(@"ISHShellExecutor[stdin]: pipe write complete and closed — wrote %zu/%lu bytes for pid=%d",
                  totalWritten, (unsigned long)dataToWrite.length, guestPid);
        });
    } else if (!stdinData) {
        NSLog(@"ISHShellExecutor[stdin]: stdin is /dev/null for pid=%d", ctx.guestPid);
    }

    // Start reader threads
    [self startReaderForPipe:[ctx stdoutPipe][0] context:ctx isStdErr:NO];
    [self startReaderForPipe:[ctx stderrPipe][0] context:ctx isStdErr:YES];

    return ctx.guestPid;
}

+ (ISHShellExecutionResult *)executeCommandSync:(NSString *)command
                                        timeout:(NSTimeInterval)timeout
                                   lineCallback:(ISHShellLineCallback)lineCallback {

    ISHShellExecutionContext *ctx = [[ISHShellExecutionContext alloc] init];
    ctx.lineCallback = lineCallback;
    ctx.waitSemaphore = dispatch_semaphore_create(0);
    ctx.startTime = [NSDate date];

    __block ISHShellExecutionResult *result = nil;

    int pid = [self executeCommand:command
                      lineCallback:lineCallback
                        completion:^(ISHShellExecutionResult *execResult) {
        result = execResult;
        dispatch_semaphore_signal(ctx.waitSemaphore);
    }];

    if (pid < 0) {
        // Execution failed
        result = [[ISHShellExecutionResult alloc] init];
        result.error = (ISHShellExecutorError)pid;
        result.exitCode = -1;
        return result;
    }

    // R20 S04: reject NaN, infinity and overflowing finite values before
    // converting seconds to dispatch nanoseconds. Such a wait must not silently
    // become forever or turn into an invalid deadline that skips cancellation.
    if (!isfinite(timeout) || timeout >= (double)INT64_MAX / NSEC_PER_SEC) {
        [self killProcessGroup:pid];
        [self finalizeTimedOutPid:pid];
        ISHShellExecutionResult *invalidTimeout = [[ISHShellExecutionResult alloc] init];
        invalidTimeout.exitCode = -1;
        invalidTimeout.error = ISHShellExecutorErrorTimeout;
        invalidTimeout.pid = pid;
        invalidTimeout.output = @"";
        invalidTimeout.errorOutput = @"";
        return invalidTimeout;
    }
    dispatch_time_t waitTime = timeout > 0
        ? dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC))
        : DISPATCH_TIME_FOREVER;

    long waitResult = dispatch_semaphore_wait(ctx.waitSemaphore, waitTime);

    if (waitResult != 0) {
        // Timeout - kill the whole process group, not just the root pid.
        // [T-ish-thread-leak] SIGKILL to root alone leaves children + their
        // emu task threads spinning (gh-NNN leak). killProcessGroup sweeps the
        // pgid + descendants and escalates SIGTERM→SIGKILL.
        [self killProcessGroup:pid];

        // Clean up HERE rather than waiting to be told the process died.
        //
        // [T-ish-shell-timeout-leak] This is the leak. The timeout path used
        // to kill and return, leaving every teardown step to the
        // ISHProcessExitedNotification that killProcessGroup was expected to
        // provoke. When that notification does not arrive — a task already
        // reaped as a zombie is skipped by the exit hook — nothing ever ran:
        // the context stayed in _activeExecutions, isCompleted stayed NO, and
        // both reader threads polled a dead pipe forever. Each timeout burned
        // two threads of a DISPATCH_QUEUE_CONCURRENT pool permanently, and
        // after roughly thirty of them no shell command could start at all,
        // with a device restart the only way back.
        //
        // Waiting on the notification was always the wrong shape: it makes
        // cleanup conditional on the cooperation of a process we have just
        // decided to kill. Now the timeout owns its own teardown, and the
        // notification (if it does arrive) is a no-op thanks to didFinalize.
        //
        // Killing first, finalising second is deliberate: the signals go out
        // while the pipes are still open, so anything the command wrote before
        // dying is still readable and lands in the result rather than being
        // discarded with the fds.
        NSLog(@"ISHShellExecutor[timeout]: pid=%d exceeded %.1fs — killed and cleaning up",
              pid, timeout);

        ISHShellExecutionContext *timedOutCtx;
        @synchronized(_activeExecutions) {
            timedOutCtx = _activeExecutions[@(pid)];
        }
        [self finalizeTimedOutPid:pid];

        // Prefer the finalised result: it carries whatever output the command
        // produced before the deadline. Only synthesise one if the context had
        // already gone (a normal exit that raced this timeout by microseconds).
        if (timedOutCtx.result) {
            result = timedOutCtx.result;
        } else {
            result = [[ISHShellExecutionResult alloc] init];
            result.error = ISHShellExecutorErrorTimeout;
            result.pid = pid;
            result.exitCode = -1;
            result.output = @"";
            result.errorOutput = @"";
        }
    }

    return result;
}

+ (BOOL)killProcess:(int)pid withSignal:(int)signal {
    struct siginfo_ info = SIGINFO_NIL;
    lock(&pids_lock);
    struct task *task = pid_get_task((dword_t)pid);
    if (task) {
        send_signal(task, signal, info);
    }
    unlock(&pids_lock);
    return task != NULL;
}

// Returns YES if `t` is `rootPid` or has `rootPid` somewhere in its parent
// chain. The caller must hold `pids_lock`. Bounded by MAX_PID to defend
// against a malformed parent cycle.
static BOOL ISHTaskIsDescendantOf(struct task *t, pid_t_ rootPid) {
    int hops = 0;
    while (t != NULL && hops < MAX_PID) {
        if (t->pid == rootPid) return YES;
        struct task *parent = t->parent;
        // [T-ish-killpg-stale-parent] Only walk to a parent the pid table
        // still vouches for.
        //
        // `task_destroy` zeroes the struct and defers the free, but it never
        // clears the `parent` pointer of the children it leaves behind. A
        // surviving child therefore keeps pointing at its dead parent, and
        // once `flush_deferred_frees` releases that block and malloc hands
        // the address to something else, the pointer is neither NULL nor
        // zeroed — it is another object's memory. Reading `->pid` off it
        // faulted (EXC_BAD_ACCESS at 0x7a8, 1.14(12), iOS 17.0).
        //
        // Re-deriving the parent through `pid_get_task` closes that: a
        // destroyed task's pid slot was set to NULL by `task_destroy`, and a
        // recycled slot returns a DIFFERENT pointer, which fails the identity
        // check below. Either way the walk stops instead of chasing freed
        // memory. Costs one table lookup per hop, on a path that already
        // scans MAX_PID entries.
        if (parent == NULL) return NO;
        pid_t_ parentPid = parent->pid;
        if (parentPid == 0 || parentPid >= MAX_PID) return NO;
        if (pid_get_task((dword_t)parentPid) != parent) return NO;
        t = parent;
        hops++;
    }
    return NO;
}

+ (void)killProcessGroup:(int)pid {
    // Signal every task belonging to this shell_execute command — matched
    // either by pgid OR by being a descendant of the root pid. The ancestry
    // arm is needed because busybox ash sometimes puts subshells into a
    // fresh process group (setpgid(0,0) for job control), which would leave
    // `sleep` and similar grandchildren invisible to a pgid-only sweep —
    // that is why the Stop button failed to kill `sleep`.
    //
    // Safety rails:
    //   - Refuse pid <= 1: pid 1 is init; an ancestry sweep rooted at init
    //     would match every task in iSH and tear the whole kernel down.
    //   - Re-verify the task pointer on the deferred SIGKILL pass. If the
    //     root has already exited and its pid was recycled to an unrelated
    //     task, the pointer comparison fails and we abort the sweep —
    //     otherwise we would kill an innocent command and its descendants.
    if (pid <= 1) {
        NSLog(@"ISHShellExecutor: refusing killProcessGroup for pid=%d", pid);
        return;
    }
    struct siginfo_ info = SIGINFO_NIL;

    lock(&pids_lock);
    struct task *rootTask = pid_get_task((dword_t)pid);
    pid_t_ pgid = 0;
    if (rootTask) {
        pgid = rootTask->group->pgid;
        for (int i = 2; i < MAX_PID; i++) {
            struct task *t = pid_get_task(i);
            if (!t) continue;
            // [T-ish-killpg-stale-parent] `task_destroy` zeroes the struct
            // before deferring the free, so a task still reachable from the
            // pid table can have a NULL group for that window.
            BOOL byPgid = (pgid != 0 && t->group != NULL && t->group->pgid == pgid);
            BOOL byAncestry = ISHTaskIsDescendantOf(t, (pid_t_)pid);
            if (byPgid || byAncestry) {
                send_signal(t, SIGTERM_, info);
            }
        }
    }
    unlock(&pids_lock);

    if (rootTask == NULL) {
        // Root already gone — don't schedule a delayed SIGKILL against a pid
        // that might already have been recycled.
        return;
    }

    // After a short delay, SIGKILL any survivors. SIGTERM may be caught
    // or, for tasks blocked inside host nanosleep, need the pthread_kill
    // wakeup that send_signal already issues — give the wakeup a chance
    // to land and the signal handler to run before escalating.
    int capturedPid = pid;
    struct task *capturedRoot = rootTask;
    pid_t_ capturedPgid = pgid;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(200 * NSEC_PER_MSEC)), dispatch_get_global_queue(0, 0), ^{
        lock(&pids_lock);
        // Verify the pid still maps to the same task struct we saw earlier.
        // pid_get_task returns NULL once task_destroy unlinks the task, and
        // a different pointer if the pid slot has been reused. Either way
        // the original command is already gone — skip the sweep.
        struct task *still = pid_get_task((dword_t)capturedPid);
        if (still != capturedRoot) {
            unlock(&pids_lock);
            return;
        }
        for (int i = 2; i < MAX_PID; i++) {
            struct task *t = pid_get_task(i);
            if (!t) continue;
            BOOL byPgid = (capturedPgid != 0 && t->group != NULL && t->group->pgid == capturedPgid);
            BOOL byAncestry = ISHTaskIsDescendantOf(t, (pid_t_)capturedPid);
            if (byPgid || byAncestry) {
                send_signal(t, SIGKILL_, info);
            }
        }
        unlock(&pids_lock);
    });
}

#pragma mark - Finalisation

/// Finish a run exactly once: capture output, stop readers, release the
/// registry entry, fire the completion callback and wake any sync waiter.
///
/// Both completion paths funnel through here — the normal exit notification
/// and the timeout self-heal — because they genuinely race. A command that
/// exits microseconds before its deadline delivers ISHProcessExitedNotification
/// while executeCommandSync is already returning from a timed-out semaphore
/// wait. Before this, the timeout path did none of this work (that was the
/// leak); doing it in both places without a guard would instead double-invoke
/// the completion callback and double-signal the semaphore.
///
/// `didFinalize` is the guard, swapped under @synchronized(ctx) so only one
/// caller can ever proceed. It is deliberately NOT `isCompleted`: that flag
/// means "readers should stop" and is set at other times too.
+ (void)finalizeContext:(ISHShellExecutionContext *)ctx
               exitCode:(int)exitCode
                  error:(ISHShellExecutorError)error {
    if (!ctx) return;

    @synchronized(ctx) {
        if (ctx.didFinalize) return;
        ctx.didFinalize = YES;
    }

    // R20 S04: normal exit finalizes only after both readers observed EOF or
    // the post-exit drain deadline expired. Force-stopping readers here would
    // truncate inherited-pipe tail output; timeout finalization still does so.
    BOOL bothEOF = ctx.stdoutEOF && ctx.stderrEOF;
    BOOL timedOut = (error == ISHShellExecutorErrorTimeout);
    if (!bothEOF && !timedOut) {
        // The bounded post-exit drain backstop may have fired. Capture what
        // the readers have already drained without racing them.
        ctx.result.exitCode = exitCode;
        ctx.result.error = error;
        if (ctx.result.duration == 0) {
            ctx.result.duration = -[ctx.startTime timeIntervalSinceNow];
        }
        ctx.result.output = [NSString stringWithFormat:@"%@%@",
            [ctx.outputRing outputText] ?: @"",
            @"\n…[post-exit drain deadline reached; inherited pipe may still be open]…"];
        ctx.result.errorOutput = @"";
        ctx.isCompleted = YES;
        [self unregisterContext:ctx];
        [ctx closePipesIfNoReaders];
        if (ctx.completion) ctx.completion(ctx.result);
        if (ctx.waitSemaphore) dispatch_semaphore_signal(ctx.waitSemaphore);
        return;
    }

    // Tell readers to stop. Any that are mid-poll return within 500ms (the
    // poll timeout) and the last one out closes the pipes.
    ctx.isCompleted = YES;
    NSString *drainNotice = bothEOF ? @"" :
        @"\n…[post-exit drain deadline reached; inherited pipe may still be open]…";

    ctx.result.exitCode = exitCode;
    ctx.result.error = error;
    if (ctx.result.duration == 0) {
        ctx.result.duration = -[ctx.startTime timeIntervalSinceNow];
    }

    // R20 S03: snapshot only the bounded head+tail. The ring already includes
    // real-byte totals and an explicit omission marker; truncation is never
    // presented as a complete result.
    ctx.result.output = [NSString stringWithFormat:@"%@%@", [ctx.outputRing outputText] ?: @"", drainNotice];
    ctx.result.errorOutput = @"";

    [self unregisterContext:ctx];

    // Closes now only if the readers have already gone; otherwise the last
    // reader out does it. Never closes an fd that is still being polled.
    [ctx closePipesIfNoReaders];

    if (ctx.completion) {
        ctx.completion(ctx.result);
    }
    if (ctx.waitSemaphore) {
        dispatch_semaphore_signal(ctx.waitSemaphore);
    }
}

+ (void)finalizeTimedOutPid:(int)pid {
    ISHShellExecutionContext *ctx;
    @synchronized(_activeExecutions) {
        ctx = _activeExecutions[@(pid)];
    }
    if (!ctx) {
        // Already finalised — the command exited normally just before the
        // deadline, or this is a second call. Nothing to do.
        return;
    }
    NSLog(@"ISHShellExecutor[timeout]: finalising pid=%d after kill (readers=%d)",
          pid, ctx.liveReaders);
    [self finalizeContext:ctx exitCode:-1 error:ISHShellExecutorErrorTimeout];
}

/// Deferred drain/sweep finalization can outlive the PID's registry entry.
/// Remove only the exact context that finalized, never its replacement.
+ (void)unregisterContext:(ISHShellExecutionContext *)ctx {
    NSNumber *key = @(ctx.guestPid);
    @synchronized(_activeExecutions) {
        if (_activeExecutions[key] == ctx) {
            [_activeExecutions removeObjectForKey:key];
        }
    }
}

#pragma mark - Process Exit Handling

// [T-ish-exit-status-decode] BEGIN decode-wait-status
/// The kernel's exit hook reports a raw wait(2) status, not an exit code:
/// `exit(n)` arrives as `n << 8` (kernel/exit.c sys_exit / sys_exit_group) and
/// a fatal signal as the signal number in the low 7 bits, plus 0x80 for a core
/// dump (kernel/signal.c do_exit_group(sig)). Shown raw, `exit 1` read as 256
/// and "command not found" (127) as 32512. Decode it the way a shell reports
/// `$?`: WEXITSTATUS for a normal exit, 128 + signal for a signal death.
/// Negative values are the executor's own sentinels (timeout / launch
/// failure) and pass through unchanged.
static int ISHDecodeWaitStatus(int status) {
    if (status < 0) return status;
    int low = status & 0x7f;
    if (low == 0) return (status >> 8) & 0xff;          // WIFEXITED  → WEXITSTATUS
    if (low == 0x7f) return 128 + ((status >> 8) & 0xff); // WIFSTOPPED → 128 + stop signal
    return 128 + low;                                    // WIFSIGNALED → 128 + WTERMSIG
}
// [T-ish-exit-status-decode] END decode-wait-status

+ (void)processDidExit:(NSNotification *)notification {
    int pid = [notification.userInfo[@"pid"] intValue];
    int rawStatus = [notification.userInfo[@"code"] intValue];
    int exitCode = ISHDecodeWaitStatus(rawStatus);

    ISHShellExecutionContext *ctx;
    @synchronized(_activeExecutions) {
        ctx = _activeExecutions[@(pid)];
        if (!ctx) return;
        // NOTE: intentionally NOT removed here. The removal now happens in
        // +finalizeContext:, after the drain window below. Removing it up
        // front left a ~200ms hole in which the sweeper could see no entry
        // for a run that had not finished, and in which a timeout could not
        // find the context it needed to finalise.
    }

    // R20 S04: a late exit notification must not mutate a result already
    // published by timeout. Publish duration only while finalization is open.
    double observedDuration = -[ctx.startTime timeIntervalSinceNow];
    @synchronized(ctx) {
        if (ctx.didFinalize) return;
        if (ctx.result.duration == 0) ctx.result.duration = observedDuration;
    }

    // Record duration immediately — the post-exit drain below must not be
    // counted as part of the command's runtime.
    NSLog(@"ISHShellExecutor[exit]: pid=%d exitCode=%d (raw status=%d) duration=%.2fs total=%llu omitted=%llu bytes",
          pid, exitCode, rawStatus, observedDuration,
          ctx.outputRing.bytesTotal, ctx.outputRing.bytesOmitted);

    // R20 S04: exit is not EOF. If both readers already drained, finalize
    // immediately (no fixed 200 ms main-queue delay). Otherwise let them drain
    // inherited descriptors until both EOF, with one bounded backstop only.
    if (ctx.stdoutEOF && ctx.stderrEOF) {
        [self finalizeContext:ctx exitCode:exitCode error:ISHShellExecutorErrorNone];
        return;
    }
    BOOL firstSchedule = NO;
    @synchronized(ctx) {
        if (!ctx.didSchedulePostExitDrain) {
            ctx.didSchedulePostExitDrain = YES;
            firstSchedule = YES;
        }
    }
    if (firstSchedule) {
        // Readers poll at 500 ms; allow a small grace for the last poll/read
        // to observe EOF, then finalize from the global queue (not main).
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1500 * NSEC_PER_MSEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            [self finalizeContext:ctx exitCode:exitCode error:ISHShellExecutorErrorNone];
        });
    }
}

#pragma mark - Pipe Reading

+ (void)startReaderForPipe:(int)fd context:(ISHShellExecutionContext *)ctx isStdErr:(BOOL)isStdErr {
    // Counted BEFORE the dispatch, not inside the block: between the two the
    // reader is already committed but has not started, and a cleanup landing
    // in that window would otherwise see zero readers and close the fd out
    // from under the one about to poll it.
    [ctx retainReader];
    OSAtomicIncrement32(&_globalLiveReaders);

    dispatch_async(_readerQueue, ^{
        @try {
            [self readPipe:fd context:ctx isStdErr:isStdErr];
        } @finally {
            // @finally so the count is right even if something above throws;
            // a reader that "leaked" only in the bookkeeping would keep the
            // pipes open forever, which is the bug being fixed here.
            int32_t remaining = OSAtomicDecrement32(&_globalLiveReaders);
            int32_t ctxRemaining = [ctx releaseReader];
            // Whoever leaves last closes the fds — by then nobody can poll
            // them. If the run was already finalised this is the close that
            // actually releases the descriptors. Using this reader's own
            // decrement result, so exactly one reader sees zero.
            if (ctxRemaining <= 0 && ctx.isCompleted) {
                [ctx closePipesIfNoReaders];
            }
            if (remaining < 0) {
                NSLog(@"ISHShellExecutor[reader]: BUG — global reader count went negative (%d)", remaining);
            }
        }
    });
}

// [T-shell-utf8-partial-lead] UTF-8 decoding for guest output (GH #428).
//
// The reader used to try NSUTF8StringEncoding on the whole decodable chunk and,
// if that failed, re-decode the WHOLE chunk (up to 4 KB) as Latin-1. Output that
// merely began mid-character - `tail -c`, `head -c`, `dd`, `cut -b` on Chinese
// text - therefore came back as mojibake from its first byte to its last, and a
// model reading a long pasted .txt that way invented the answer. Decoding is now
// per character; only chunks that are clearly not text keep the Latin-1 view.

/// Length of the well-formed UTF-8 sequence at b[i] (Unicode Table 3-7: no
/// overlongs, no surrogates, nothing above U+10FFFF), or 0 if there is none.
static NSUInteger ISHUTF8SequenceLength(const uint8_t *b, NSUInteger i, NSUInteger len) {
    uint8_t c = b[i];
    if (c < 0x80) return 1;
    NSUInteger n;
    uint8_t lo = 0x80, hi = 0xBF;  // allowed range of the SECOND byte
    if (c >= 0xC2 && c <= 0xDF) n = 2;
    else if (c == 0xE0) { n = 3; lo = 0xA0; }
    else if ((c >= 0xE1 && c <= 0xEC) || c == 0xEE || c == 0xEF) n = 3;
    else if (c == 0xED) { n = 3; hi = 0x9F; }
    else if (c == 0xF0) { n = 4; lo = 0x90; }
    else if (c >= 0xF1 && c <= 0xF3) n = 4;
    else if (c == 0xF4) { n = 4; hi = 0x8F; }
    else return 0;
    if (i + n > len) return 0;
    if (b[i + 1] < lo || b[i + 1] > hi) return 0;
    for (NSUInteger k = 2; k < n; k++) {
        if ((b[i + k] & 0xC0) != 0x80) return 0;
    }
    return n;
}

/// Bytes an ill-formed sequence at b[i] spans, so a truncated character costs
/// ONE replacement: its lead byte plus the continuation bytes that follow it,
/// up to what the lead byte promised. A stray byte spans 1.
static NSUInteger ISHUTF8InvalidSpan(const uint8_t *b, NSUInteger i, NSUInteger len) {
    uint8_t c = b[i];
    NSUInteger want = (c >= 0xC2 && c <= 0xDF) ? 2 : (c >= 0xE0 && c <= 0xEF) ? 3 : (c >= 0xF0 && c <= 0xF4) ? 4 : 1;
    NSUInteger span = 1;
    while (span < want && i + span < len && (b[i + span] & 0xC0) == 0x80) span++;
    return span;
}

/// Decode one complete chunk (no sequence is still waiting for more bytes).
static NSString *ISHDecodeUTF8Chunk(const uint8_t *b, NSUInteger len) {
    if (len == 0) return @"";
    NSString *fast = [[NSString alloc] initWithBytes:b length:len encoding:NSUTF8StringEncoding];
    if (fast) return fast;

    // Output that starts mid-character: drop up to 3 orphan continuation bytes
    // (a UTF-8 character is at most 4 bytes, so at most 3 can be cut off).
    NSUInteger start = 0;
    while (start < len && start < 3 && (b[start] & 0xC0) == 0x80) start++;

    // Text or binary? Judged on what follows the orphans, so a short chunk that
    // only starts mid-character is not mistaken for binary. More than a quarter
    // invalid = not UTF-8 text (e.g. `cat` of an executable): keep the Latin-1
    // rendering such output always had, for the WHOLE chunk.
    // A character cut off by the END of the chunk (only at EOF, where nothing
    // is held back) is a truncation, not evidence of binary: it is not counted.
    NSUInteger invalid = 0;
    for (NSUInteger i = start; i < len; ) {
        NSUInteger n = ISHUTF8SequenceLength(b, i, len);
        if (n) { i += n; continue; }
        NSUInteger span = ISHUTF8InvalidSpan(b, i, len);
        BOOL truncatedAtEnd = (i + span == len) && b[i] >= 0xC2 && b[i] <= 0xF4;
        if (!truncatedAtEnd) invalid += span;
        i += span;
    }
    if (invalid * 4 > len - start) {
        return [[NSString alloc] initWithBytes:b length:len encoding:NSISOLatin1StringEncoding] ?: @"";
    }

    // Text with a few bad bytes: decode valid runs, one U+FFFD per bad sequence.
    NSMutableString *out = [NSMutableString stringWithCapacity:len];
    NSUInteger runStart = start, i = start;
    while (i < len) {
        NSUInteger n = ISHUTF8SequenceLength(b, i, len);
        if (n) { i += n; continue; }
        if (i > runStart) {
            NSString *run = [[NSString alloc] initWithBytes:b + runStart length:i - runStart encoding:NSUTF8StringEncoding];
            if (run) [out appendString:run];
        }
        [out appendString:@"\uFFFD"];
        i += ISHUTF8InvalidSpan(b, i, len);
        runStart = i;
    }
    if (len > runStart) {
        NSString *run = [[NSString alloc] initWithBytes:b + runStart length:len - runStart encoding:NSUTF8StringEncoding];
        if (run) [out appendString:run];
    }
    return out;
}

+ (NSString *)decodeShellOutputFromPending:(NSMutableData *)pending isFinal:(BOOL)isFinal {
    NSUInteger len = pending.length;
    if (len == 0) return @"";
    const uint8_t *b = (const uint8_t *)pending.bytes;
    NSUInteger take = len;
    if (!isFinal) {
        // Keep an incomplete trailing sequence for the next read (unchanged).
        take = [self lastCompleteUTF8Length:b length:len];
        if (take == 0) {
            // Nothing decodable before the tail. A lone, still-incomplete
            // character (a valid lead byte with fewer continuation bytes than it
            // needs) waits for the rest - the old code decoded it as Latin-1 on
            // the spot. Anything else (only orphan continuation bytes, an
            // invalid lead byte) cannot be completed: decode it now.
            uint8_t c = b[0];
            NSUInteger want = (c >= 0xC2 && c <= 0xDF) ? 2 : (c >= 0xE0 && c <= 0xEF) ? 3 : (c >= 0xF0 && c <= 0xF4) ? 4 : 0;
            if (want > len) return @"";
            take = len;
        }
    }
    NSString *text = ISHDecodeUTF8Chunk(b, take);
    [pending replaceBytesInRange:NSMakeRange(0, take) withBytes:NULL length:0];
    return text;
}

/// Return the length of the longest prefix that is valid UTF-8.
/// If trailing bytes form an incomplete multi-byte sequence, they are excluded.
+ (NSUInteger)lastCompleteUTF8Length:(const uint8_t *)bytes length:(NSUInteger)len {
    if (len == 0) return 0;
    // Walk backwards from the end to find an incomplete UTF-8 sequence.
    // UTF-8 continuation bytes are 10xxxxxx (0x80-0xBF).
    NSUInteger i = len;
    // Skip trailing continuation bytes
    while (i > 0 && (bytes[i - 1] & 0xC0) == 0x80) {
        i--;
    }
    if (i == 0) {
        // All continuation bytes with no leading byte — not valid UTF-8
        return 0;
    }
    // bytes[i-1] is either ASCII (0x00-0x7F) or a leading byte (0xC0-0xFF)
    uint8_t lead = bytes[i - 1];
    if ((lead & 0x80) == 0) {
        // ASCII byte — sequence is complete
        return len;
    }
    // Determine expected sequence length from the leading byte
    NSUInteger seqLen;
    if ((lead & 0xE0) == 0xC0) seqLen = 2;
    else if ((lead & 0xF0) == 0xE0) seqLen = 3;
    else if ((lead & 0xF8) == 0xF0) seqLen = 4;
    else return i - 1; // Invalid leading byte — exclude it
    // Count actual bytes in this sequence: leading byte + continuation bytes after it
    NSUInteger actualLen = len - (i - 1);
    if (actualLen >= seqLen) {
        // Sequence is complete
        return len;
    }
    // Incomplete sequence — exclude it
    return i - 1;
}

+ (void)readPipe:(int)fd context:(ISHShellExecutionContext *)ctx isStdErr:(BOOL)isStdErr {
    char buffer[4096];
    const char *streamName = isStdErr ? "stderr" : "stdout";
    int idlePollCount = 0; // consecutive poll timeouts with no data
    // R20 S03: incremental UTF-8/CRLF state is fixed-size and owned by this
    // reader. Output bytes enter the shared hard-bounded ring immediately;
    // nothing here accumulates an unbounded line or schedules per-line main
    // queue blocks. The final completion publishes one bounded snapshot.
    NSMutableData *lineBuffer = [NSMutableData data];
    NSMutableData *pendingBytes = [NSMutableData data];
    uint8_t utf8CarryStorage[4] = {0};
    uint8_t *utf8Carry = utf8CarryStorage;
    __block NSUInteger utf8CarryLen = 0;
    __block BOOL pendingCR = NO;
    void (^flushLine)(void) = ^{
        if (lineBuffer.length > 0) {
            [ctx.outputRing appendBytes:lineBuffer.bytes length:lineBuffer.length];
            [lineBuffer setLength:0];
        }
    };
    void (^consumeScalar)(uint32_t scalar) = ^(uint32_t scalar) {
        if (scalar == '\r') {
            if (pendingCR) flushLine();
            pendingCR = YES;
            flushLine();
        } else if (scalar == '\n') {
            if (pendingCR) { pendingCR = NO; }
            else flushLine();
        } else {
            pendingCR = NO;
            uint8_t bytes[4];
            NSUInteger n = 0;
            if (scalar < 0x80) { bytes[n++] = (uint8_t)scalar; }
            else if (scalar < 0x800) {
                bytes[n++] = (uint8_t)(0xC0 | (scalar >> 6));
                bytes[n++] = (uint8_t)(0x80 | (scalar & 0x3F));
            } else if (scalar < 0x10000) {
                bytes[n++] = (uint8_t)(0xE0 | (scalar >> 12));
                bytes[n++] = (uint8_t)(0x80 | ((scalar >> 6) & 0x3F));
                bytes[n++] = (uint8_t)(0x80 | (scalar & 0x3F));
            } else {
                bytes[n++] = (uint8_t)(0xF0 | (scalar >> 18));
                bytes[n++] = (uint8_t)(0x80 | ((scalar >> 12) & 0x3F));
                bytes[n++] = (uint8_t)(0x80 | ((scalar >> 6) & 0x3F));
                bytes[n++] = (uint8_t)(0x80 | (scalar & 0x3F));
            }
            [lineBuffer appendBytes:bytes length:n];
            if (lineBuffer.length >= 16 * 1024) flushLine();
        }
    };
    void (^consumeUTF8)(const uint8_t *, NSUInteger, BOOL) = ^(const uint8_t *bytes, NSUInteger len, BOOL final) {
        uint8_t combined[8];
        NSUInteger combinedLen = 0;
        if (utf8CarryLen > 0) {
            memcpy(combined, utf8Carry, utf8CarryLen);
            combinedLen = utf8CarryLen;
            utf8CarryLen = 0;
        }
        NSUInteger index = 0;
        while (index < len) {
            uint8_t lead = bytes[index];
            NSUInteger need = 0;
            if (lead < 0x80) need = 1;
            else if (lead >= 0xC2 && lead <= 0xDF) need = 2;
            else if (lead >= 0xE0 && lead <= 0xEF) need = 3;
            else if (lead >= 0xF0 && lead <= 0xF4) need = 4;
            if (need == 0) {
                if (combinedLen > 0) { consumeScalar(0xFFFD); combinedLen = 0; }
                consumeScalar(0xFFFD);
                index++;
                continue;
            }
            if (combinedLen > 0) {
                // Previous chunk ended inside a scalar. Append up to need.
                while (combinedLen < need && index < len) combined[combinedLen++] = bytes[index++];
                if (combinedLen < need) {
                    if (!final) memcpy(utf8Carry, combined, combinedLen), utf8CarryLen = combinedLen;
                    else consumeScalar(0xFFFD);
                    break;
                }
                uint32_t cp = 0;
                BOOL valid = (combined[0] < 0x80 && need == 1)
                    || (need == 2 && combined[1] >= 0x80 && combined[1] <= 0xBF)
                    || (need == 3 && combined[1] >= (combined[0] == 0xE0 ? 0xA0 : 0x80) && combined[1] <= (combined[0] == 0xED ? 0x9F : 0xBF)
                        && combined[2] >= 0x80 && combined[2] <= 0xBF)
                    || (need == 4 && combined[1] >= (combined[0] == 0xF0 ? 0x90 : 0x80) && combined[1] <= (combined[0] == 0xF4 ? 0x8F : 0xBF)
                        && combined[2] >= 0x80 && combined[2] <= 0xBF && combined[3] >= 0x80 && combined[3] <= 0xBF);
                if (valid) {
                    if (need == 1) cp = combined[0];
                    else if (need == 2) cp = ((uint32_t)(combined[0] & 0x1F) << 6) | (combined[1] & 0x3F);
                    else if (need == 3) cp = ((uint32_t)(combined[0] & 0x0F) << 12) | ((uint32_t)(combined[1] & 0x3F) << 6) | (combined[2] & 0x3F);
                    else cp = ((uint32_t)(combined[0] & 0x07) << 18) | ((uint32_t)(combined[1] & 0x3F) << 12) | ((uint32_t)(combined[2] & 0x3F) << 6) | (combined[3] & 0x3F);
                    consumeScalar(cp);
                } else {
                    consumeScalar(0xFFFD);
                }
                combinedLen = 0;
                continue;
            }
            if (index + need > len) {
                if (!final) {
                    memcpy(utf8Carry, bytes + index, len - index);
                    utf8CarryLen = len - index;
                    break;
                }
                // EOF with a truncated lead/sequence: one replacement.
                consumeScalar(0xFFFD);
                break;
            }
            uint32_t cp = 0;
            BOOL valid = (need == 1)
                || (need == 2 && bytes[index + 1] >= 0x80 && bytes[index + 1] <= 0xBF)
                || (need == 3 && bytes[index + 1] >= (lead == 0xE0 ? 0xA0 : 0x80) && bytes[index + 1] <= (lead == 0xED ? 0x9F : 0xBF)
                    && bytes[index + 2] >= 0x80 && bytes[index + 2] <= 0xBF)
                || (need == 4 && bytes[index + 1] >= (lead == 0xF0 ? 0x90 : 0x80) && bytes[index + 1] <= (lead == 0xF4 ? 0x8F : 0xBF)
                    && bytes[index + 2] >= 0x80 && bytes[index + 2] <= 0xBF && bytes[index + 3] >= 0x80 && bytes[index + 3] <= 0xBF);
            if (valid) {
                if (need == 1) cp = lead;
                else if (need == 2) cp = ((uint32_t)(lead & 0x1F) << 6) | (bytes[index + 1] & 0x3F);
                else if (need == 3) cp = ((uint32_t)(lead & 0x0F) << 12) | ((uint32_t)(bytes[index + 1] & 0x3F) << 6) | (bytes[index + 2] & 0x3F);
                else cp = ((uint32_t)(lead & 0x07) << 18) | ((uint32_t)(bytes[index + 1] & 0x3F) << 12) | ((uint32_t)(bytes[index + 2] & 0x3F) << 6) | (bytes[index + 3] & 0x3F);
                consumeScalar(cp);
            } else {
                consumeScalar(0xFFFD);
            }
            index += need;
        }
    };

    // Use poll() instead of non-blocking read + usleep for reliable EOF detection
    struct pollfd pfd = { .fd = fd, .events = POLLIN };

    // Backstop against a reader outliving every other mechanism.
    //
    // The loop below exits on isCompleted, EOF, or a poll/read error, which
    // covers every path we know of. This deadline exists for the ones we do
    // not: a thread stuck here is not merely idle, it holds a slot in a
    // concurrent GCD queue, and enough of them stop the app from running any
    // command at all. Bounding the loop turns "device needs a restart" into
    // "one command's tail output was truncated".
    //
    // Deliberately generous — this must never cut a legitimately long-running
    // command short. A build or a package install can quietly produce nothing
    // for a long time; ISHShellExecutorReaderMaxLifetime is far beyond any
    // timeout a caller passes, so in practice only a stranded reader reaches
    // it. Hitting it at all is a bug, so it logs loudly.
    NSDate *readerDeadline = [NSDate dateWithTimeIntervalSinceNow:
                              ISHShellExecutorReaderMaxLifetime];

    while (!ctx.isCompleted) {
        if ([readerDeadline timeIntervalSinceNow] <= 0) {
            NSLog(@"ISHShellExecutor[reader]: %s hit the %.0fs lifetime cap for pid=%d "
                  @"(isCompleted=%d) — abandoning to protect the thread pool",
                  streamName, (double)ISHShellExecutorReaderMaxLifetime,
                  ctx.guestPid, ctx.isCompleted);
            break;
        }

        // poll with 500ms timeout so we periodically check isCompleted
        int pr = poll(&pfd, 1, 500);

        if (pr < 0) {
            if (errno == EINTR) continue;
            NSLog(@"ISHShellExecutor[reader]: %s poll error (errno=%d) for pid=%d", streamName, errno, ctx.guestPid);
            break; // poll error
        }

        if (pr == 0) {
            // Timeout — just loop back to check isCompleted
            idlePollCount++;
            // Log every 10s (20 x 500ms) of idle
            if (idlePollCount % 20 == 0) {
                NSLog(@"ISHShellExecutor[reader]: %s idle for %ds, pid=%d still running (no output, no exit)",
                      streamName, idlePollCount / 2, ctx.guestPid);
            }
            continue;
        }

        idlePollCount = 0; // reset on any activity

        // POLLHUP/POLLERR without POLLIN means pipe closed
        if ((pfd.revents & (POLLHUP | POLLERR)) && !(pfd.revents & POLLIN)) {
            NSLog(@"ISHShellExecutor[reader]: %s pipe closed (revents=0x%x) for pid=%d", streamName, pfd.revents, ctx.guestPid);
            break;
        }

        ssize_t bytesRead = read(fd, buffer, sizeof(buffer) - 1);

        if (bytesRead > 0) {
            [pendingBytes appendBytes:buffer length:bytesRead];
            consumeUTF8((const uint8_t *)pendingBytes.bytes, pendingBytes.length, NO);
            [pendingBytes setLength:0];

        } else if (bytesRead == 0) {
            // EOF - pipe closed
            NSLog(@"ISHShellExecutor[reader]: %s EOF for pid=%d", streamName, ctx.guestPid);
            break;
        } else {
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                continue; // spurious wakeup, poll again
            }
            NSLog(@"ISHShellExecutor[reader]: %s read error (errno=%d) for pid=%d", streamName, errno, ctx.guestPid);
            break;
        }
    }

    // Flush any remaining pending bytes (incomplete UTF-8 at EOF), including
    // a split scalar, then emit the final bounded line into the shared ring.
    if (pendingBytes.length > 0) {
        consumeUTF8((const uint8_t *)pendingBytes.bytes, pendingBytes.length, YES);
        [pendingBytes setLength:0];
    } else if (utf8CarryLen > 0) {
        consumeUTF8((const uint8_t *)"", 0, YES);
    }
    pendingCR = NO;
    flushLine();
    if (isStdErr) ctx.stderrEOF = YES; else ctx.stdoutEOF = YES;
    // Normal exit is finalized only by processDidExit (when EOF is already
    // observed) or by its single bounded post-exit backstop. Timeout/abandon
    // calls finalizeTimedOutPid directly. Do not call finalizeContext from a
    // reader, which could race the kernel's exitCode/status assignment.
}

/// Coalesced delivery of a `\r` progress segment.
///
/// A download can emit dozens of updates per second; one main-queue block per
/// update is exactly the starvation pattern the line callback comment warns
/// about. Only the newest text is kept, and at most one delivery is scheduled
/// per ISHShellPartialDispatchInterval.
static void ISHDeliverPartial(ISHShellExecutionContext *ctx, NSString *text, BOOL isStdErr) {
    if (ctx.partialCallback == nil) return;
    @synchronized (ctx) {
        ctx.pendingPartial = text;
        ctx.pendingPartialIsStdErr = isStdErr;
        if (ctx.partialScheduled) return;
        ctx.partialScheduled = YES;
        NSTimeInterval elapsed = CFAbsoluteTimeGetCurrent() - ctx.lastPartialDispatch;
        NSTimeInterval wait = MAX(0, ISHShellPartialDispatchInterval - elapsed);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NSString *payload = nil;
            BOOL payloadErr = NO;
            @synchronized (ctx) {
                payload = ctx.pendingPartial;
                payloadErr = ctx.pendingPartialIsStdErr;
                ctx.pendingPartial = nil;
                ctx.partialScheduled = NO;
                ctx.lastPartialDispatch = CFAbsoluteTimeGetCurrent();
            }
            if (payload.length > 0) ctx.partialCallback(payload, payloadErr);
        });
    }
}

+ (void)processLines:(NSMutableString *)lineBuffer
             context:(ISHShellExecutionContext *)ctx
        outputBuffer:(NSMutableString *)outputBuffer
            isStdErr:(BOOL)isStdErr {

    // [T-shell-progress-cr] Split on BOTH separators.
    //
    // Progress bars (curl, wget, pip, yt-dlp) write "\r<status>" and never a
    // newline, so the old "\n"-only loop held the entire download in
    // lineBuffer and emitted nothing until exit. Output bytes are preserved:
    // a partial segment is appended to outputBuffer followed by "\r", which
    // is exactly what the old code accumulated, and sanitizeTerminalOutput
    // still folds it the same way. CRLF is consumed as one terminator so no
    // spurious empty line is produced.
    while (YES) {
        NSRange nl = [lineBuffer rangeOfString:@"\n"];
        NSRange cr = [lineBuffer rangeOfString:@"\r"];
        if (nl.location == NSNotFound && cr.location == NSNotFound) break;

        BOOL atCR = (cr.location != NSNotFound) &&
                    (nl.location == NSNotFound || cr.location < nl.location);
        NSUInteger cut = atCR ? cr.location : nl.location;
        NSString *segment = [lineBuffer substringToIndex:cut];

        if (atCR) {
            BOOL crlf = (cut + 1 < lineBuffer.length) &&
                        ([lineBuffer characterAtIndex:cut + 1] == '\n');
            [lineBuffer deleteCharactersInRange:NSMakeRange(0, cut + (crlf ? 2 : 1))];

            @synchronized(outputBuffer) {
                [outputBuffer appendString:segment];
                [outputBuffer appendString:crlf ? @"\r\n" : @"\r"];
            }

            if (crlf) {
                // A CRLF-terminated segment is a real line, not a progress
                // update (Windows-style output, or a progress bar's final
                // newline). Hand it to the line callback like any other line.
                if (ctx.lineCallback) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        ctx.lineCallback(segment, isStdErr);
                    });
                }
            } else {
                ISHDeliverPartial(ctx, segment, isStdErr);
            }
        } else {
            [lineBuffer deleteCharactersInRange:NSMakeRange(0, cut + 1)];
            @synchronized(outputBuffer) {
                [outputBuffer appendString:segment];
                [outputBuffer appendString:@"\n"];
            }
            if (ctx.lineCallback) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    ctx.lineCallback(segment, isStdErr);
                });
            }
        }
    }
}

@end
