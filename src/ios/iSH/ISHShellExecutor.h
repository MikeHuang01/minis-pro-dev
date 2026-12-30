//
//  ISHShellExecutor.h
//  iSH
//
//  Shell execution interface with line-by-line output and process completion
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, ISHShellExecutorError) {
    ISHShellExecutorErrorNone = 0,
    ISHShellExecutorErrorProcessCreationFailed = -1,
    ISHShellExecutorErrorExecFailed = -2,
    ISHShellExecutorErrorTimeout = -3,
    ISHShellExecutorErrorCancelled = -4,
};

@interface ISHShellExecutionResult : NSObject

/// Exit code of the shell process (0 = success)
@property (nonatomic, readonly) int exitCode;

/// Guest process PID
@property (nonatomic, readonly) int pid;

/// Error code if execution failed
@property (nonatomic, readonly) ISHShellExecutorError error;

/// Complete stdout output (all lines joined)
@property (nonatomic, readonly, copy) NSString *output;

/// Complete stderr output (all lines joined)
@property (nonatomic, readonly, copy) NSString *errorOutput;

/// Execution duration in seconds
@property (nonatomic, readonly) NSTimeInterval duration;

@end

/// Bounded, coalesced main-queue preview. Use the completion for the transcript.
/// @param line Most recent output fragment (may contain line separators)
/// @param isStdErr YES if from stderr, NO if from stdout
typedef void (^ISHShellLineCallback)(NSString *line, BOOL isStdErr);

/// Partial-line callback: called for each `\r`-terminated segment.
///
/// Tools that draw a progress bar (curl, wget, pip, yt-dlp) do it by writing
/// "\r<status>" and returning the cursor to column 0 without ever emitting a
/// newline. Splitting on "\n" alone therefore produced no callback at all
/// until the command finished — the UI showed a single "Executing…" row for
/// the whole download and users concluded the app had hung.
///
/// `partial` is the current text of the line being overwritten. It is NOT
/// final: the next call supersedes it. Callers should coalesce (the UI only
/// needs the latest one) and must not append it to the transcript.
typedef void (^ISHShellPartialCallback)(NSString *partial, BOOL isStdErr);

/// Throttle for ISHShellPartialCallback dispatches. curl can emit a progress
/// update per read() chunk; one main-queue block per chunk starves everything
/// else (the same failure mode documented for line callbacks). 12 Hz keeps a
/// progress bar visibly smooth without flooding the main queue.
static const NSTimeInterval ISHShellPartialDispatchInterval = 1.0 / 12.0;

/// Completion callback block: called when process exits
/// @param result Execution result containing exit code and outputs
typedef void (^ISHShellCompletionCallback)(ISHShellExecutionResult *result);

/// One launch only. Cancellation before attachment is remembered; later
/// cancellation is addressed to the original context, never a recycled PID.
@interface ISHShellJobToken : NSObject
- (NSString *)snapshot;
- (void)stop;
@end

@interface ISHShellExecutor : NSObject

/// Kernel hook only; task is an identity, never dereferenced asynchronously.
+ (void)observeExitOfTask:(const void *)task pid:(int)pid rawStatus:(int)rawStatus;

+ (int)executeExecutable:(NSString *)executable
               arguments:(nullable NSArray<NSString *> *)arguments
             environment:(nullable NSDictionary<NSString *, NSString *> *)environment
               stdinData:(nullable NSData *)stdinData
               fsContext:(uint64_t)fsContext
                jobToken:(ISHShellJobToken *)jobToken
            lineCallback:(nullable ISHShellLineCallback)lineCallback
         partialCallback:(nullable ISHShellPartialCallback)partialCallback
              completion:(nullable ISHShellCompletionCallback)completion;

/// Execute a shell command with line-by-line output callback
/// @param command Shell command to execute (will be passed to /bin/sh -c)
/// @param lineCallback Called for each line of output (on main queue), can be nil
/// @param completion Called when process exits (on main queue), can be nil
/// @return Guest process PID, or negative error code on failure
+ (int)executeCommand:(NSString *)command
         lineCallback:(nullable ISHShellLineCallback)lineCallback
           completion:(nullable ISHShellCompletionCallback)completion;

/// Execute a shell command with array of arguments
/// @param executable Path to executable (e.g., "/bin/ls")
/// @param arguments Array of arguments (e.g., @[@"-la", @"/tmp"])
/// @param environment Dictionary of environment variables (nil = default)
/// @param lineCallback Called for each line of output (on main queue), can be nil
/// @param completion Called when process exits (on main queue), can be nil
/// @return Guest process PID, or negative error code on failure
+ (int)executeExecutable:(NSString *)executable
               arguments:(nullable NSArray<NSString *> *)arguments
             environment:(nullable NSDictionary<NSString *, NSString *> *)environment
            lineCallback:(nullable ISHShellLineCallback)lineCallback
              completion:(nullable ISHShellCompletionCallback)completion;

/// Execute an executable with data fed to stdin via pipe.
/// @param executable Path to executable (e.g., "/bin/sh")
/// @param arguments Array of arguments (e.g., @[])
/// @param environment Dictionary of environment variables (nil = default)
/// @param stdinData Data to write to the process's stdin (pipe is closed after write)
/// @param lineCallback Called for each line of output (on main queue), can be nil
/// @param completion Called when process exits (on main queue), can be nil
/// @return Guest process PID, or negative error code on failure
+ (int)executeExecutable:(NSString *)executable
               arguments:(nullable NSArray<NSString *> *)arguments
             environment:(nullable NSDictionary<NSString *, NSString *> *)environment
               stdinData:(nullable NSData *)stdinData
            lineCallback:(nullable ISHShellLineCallback)lineCallback
              completion:(nullable ISHShellCompletionCallback)completion;

/// Execute an executable, stamping the new task group with an opaque
/// fs_context value before exec. The value is inherited by all children
/// and is visible to the fakefs path-translate hook via
/// current->group->fs_context. Passing 0 is equivalent to the methods
/// above and gives the default global view.
/// @param fsContext Opaque context value (0 = no override)
+ (int)executeExecutable:(NSString *)executable
               arguments:(nullable NSArray<NSString *> *)arguments
             environment:(nullable NSDictionary<NSString *, NSString *> *)environment
               stdinData:(nullable NSData *)stdinData
               fsContext:(uint64_t)fsContext
            lineCallback:(nullable ISHShellLineCallback)lineCallback
              completion:(nullable ISHShellCompletionCallback)completion;

/// Same as above plus a `\r`-aware partial callback (progress-bar support).
/// `partialCallback` may be nil; behaviour is then identical to the old call.
+ (int)executeExecutable:(NSString *)executable
               arguments:(nullable NSArray<NSString *> *)arguments
             environment:(nullable NSDictionary<NSString *, NSString *> *)environment
               stdinData:(nullable NSData *)stdinData
               fsContext:(uint64_t)fsContext
            lineCallback:(nullable ISHShellLineCallback)lineCallback
         partialCallback:(nullable ISHShellPartialCallback)partialCallback
              completion:(nullable ISHShellCompletionCallback)completion;

/// Execute a shell command and wait synchronously for completion
/// @param command Shell command to execute
/// @param timeout Maximum wait time in seconds (0 = no timeout)
/// @param lineCallback Called for each line of output, can be nil
/// @return Execution result
+ (ISHShellExecutionResult *)executeCommandSync:(NSString *)command
                                        timeout:(NSTimeInterval)timeout
                                   lineCallback:(nullable ISHShellLineCallback)lineCallback;

/// Kill a running process
/// @param pid Guest process PID (returned from execute methods)
/// @param signal Signal to send (default: SIGKILL)
/// @return YES if process was found and signaled
+ (BOOL)killProcess:(int)pid withSignal:(int)signal;

/// Kill a process and all children in its process group.
/// First sends SIGTERM to the group, waits briefly, then sends SIGKILL.
/// @param pid Guest process PID — its pgid is used to find the group
+ (void)killProcessGroup:(int)pid;

/// Finish a timed-out command's bookkeeping without waiting to be told the
/// process died.
///
/// [T-ish-shell-timeout-leak] Call this from EVERY timeout path, right after
/// killProcessGroup:. Teardown used to be driven solely by
/// ISHProcessExitedNotification, which does not arrive for a task already
/// reaped as a zombie — the context then stayed registered forever and its two
/// reader threads polled a dead pipe for the life of the process. Around thirty
/// such timeouts exhaust the concurrent queue's worker pool, after which no
/// shell command runs at all and only a device restart recovers.
///
/// Safe to call when the command actually did exit in time, or more than once:
/// the context finalises at most once, and an unknown pid is ignored. So a
/// timeout racing a normal exit cannot double-invoke a completion callback.
///
/// @param pid Guest process PID whose context should be released
+ (void)finalizeTimedOutPid:(int)pid;

/// Snapshot of the leak-guard counters, e.g.
/// `activeExecutions=0 liveReaders=0 sweptContexts=0`.
///
/// `liveReaders` is the number that matters: it should return to 0 shortly
/// after every command ends. A value that only climbs is this leak recurring.
+ (NSString *)leakGuardStatus;

/// [T-shell-utf8-partial-lead] Decode the bytes a guest process wrote, as the
/// stdout/stderr reader does. `pending` holds bytes read but not yet decoded;
/// the decodable prefix is removed from it and returned as text, and an
/// incomplete multi-byte sequence at the end stays in `pending` for the next
/// read (unless `isFinal`, at EOF, where everything is flushed).
///
/// UTF-8 is decoded per character, never by switching the whole chunk's
/// encoding: up to 3 orphan continuation bytes at the start (output that
/// begins mid-character, e.g. `tail -c` / `head -c` / `dd` / `cut -b` on
/// UTF-8 text) are dropped, and any other invalid byte becomes U+FFFD. Only a
/// chunk that is clearly not UTF-8 (more than a quarter of its bytes invalid,
/// i.e. binary such as `cat` of an executable) is decoded as Latin-1, which is
/// how all non-UTF-8 output was shown before.
///
/// Pure: no iSH state, safe to call from tests.
+ (NSString *)decodeShellOutputFromPending:(NSMutableData *)pending isFinal:(BOOL)isFinal;

@end

NS_ASSUME_NONNULL_END
