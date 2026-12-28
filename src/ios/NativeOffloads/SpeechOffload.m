//
//  SpeechOffload.m
//  MinisApp
//
//  Native offload handler for `apple-speech`.
//  Subcommands: transcribe, languages, status
//

#import <Foundation/Foundation.h>
#import <Speech/Speech.h>
#import <AVFoundation/AVFoundation.h>
#import "NativeOffloadUtils.h"
#include "kernel/native_offload.h"
#include <unistd.h>
#include <math.h>
#import "Minis-Swift.h"
#include "kernel/task.h"

static NSString *const TOOL_NAME = @"apple-speech";

static NSString *const HELP_TEXT =
    @"apple-speech - Speech recognition (audio → text)\n"
     "\n"
     "USAGE:\n"
     "  apple-speech <command> [options]\n"
     "\n"
     "COMMANDS:\n"
     "  transcribe   Transcribe from system mic or an audio file\n"
     "  languages    List available speech recognition locales\n"
     "  status       Check speech recognition availability\n"
     "\n"
     "OPTIONS:\n"
     "  --help, -h           Show this help message\n"
     "  --compact            Minimize JSON output\n"
     "  -q, --quiet          Output only data field\n"
     "  --source <mic|path>  Source is system mic (default) or audio file path\n"
     "  --duration <seconds> Recording duration for mic source (default: 10, max: 60)\n"
     "  --language <locale>  Recognition locale (default: auto, e.g. en-US, zh-CN)\n"
     "  --engine <engine>    system (default), provider, or auto\n"
     "                       provider uploads audio to the configured Voice Input model.\n"
     "                       auto uses system first; if unavailable it may upload to that model.\n"
     "                       Provider requests may incur charges. Files: max 10 minutes for provider.\n"
     "  --on-device          Require local system recognition; never upload or fall back.\n"
     "\n"
     "EXAMPLES:\n"
     "  apple-speech transcribe --duration 5\n"
     "  apple-speech transcribe --source mic --duration 5\n"
     "  apple-speech transcribe --source /var/minis/attachments/meeting.m4a\n"
     "  apple-speech transcribe --language zh-CN --duration 15\n"
     "  apple-speech transcribe --on-device\n"
     "  apple-speech transcribe --engine provider --source /var/minis/attachments/meeting.m4a\n"
     "  apple-speech languages\n"
     "  apple-speech status\n";

static BOOL source_is_mic(NSString *source) {
    if (!source || source.length == 0) return YES;

    NSString *normalized = [[source stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
    return [normalized isEqualToString:@"mic"]
        || [normalized isEqualToString:@"system-mic"]
        || [normalized isEqualToString:@"system_mic"]
        || [normalized isEqualToString:@"microphone"];
}

static NSString *resolved_audio_file_path(NSString *sourcePath) {
    if (!sourcePath || sourcePath.length == 0) return nil;

    NSString *candidate = [sourcePath stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (candidate.length == 0) return nil;

    if (![candidate hasPrefix:@"/"]) {
        return candidate;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *mapped = noff_resolve_host_path(candidate);
    BOOL mappedExists = mapped && [fm fileExistsAtPath:mapped];
    BOOL rawExists = [fm fileExistsAtPath:candidate];

    if (mappedExists) return mapped;
    if (rawExists) return candidate;
    return mapped ?: candidate;
}

static NSString *auth_status_string(SFSpeechRecognizerAuthorizationStatus status) {
    switch (status) {
        case SFSpeechRecognizerAuthorizationStatusAuthorized:    return @"authorized";
        case SFSpeechRecognizerAuthorizationStatusDenied:        return @"denied";
        case SFSpeechRecognizerAuthorizationStatusRestricted:    return @"restricted";
        case SFSpeechRecognizerAuthorizationStatusNotDetermined: return @"not_determined";
        default: return @"unknown";
    }
}

static int cmd_status(int stdout_fd, BOOL compact, BOOL quiet) {
    SFSpeechRecognizerAuthorizationStatus authStatus = [SFSpeechRecognizer authorizationStatus];
    SFSpeechRecognizer *recognizer = [[SFSpeechRecognizer alloc] init];

    __block NSString *model = nil;
    if (NSThread.isMainThread) model = [MinisSpeechProviderBridge configuredInputLabel];
    else dispatch_sync(dispatch_get_main_queue(), ^{ model = [MinisSpeechProviderBridge configuredInputLabel]; });
    NSDictionary *data = @{
        @"voice_input_model": model ?: [NSNull null],
        @"default_engine": @"system",
        @"authorization_status": auth_status_string(authStatus),
        @"is_available": @(recognizer.isAvailable),
        @"locale": recognizer.locale.localeIdentifier ?: @"unknown",
        @"supports_on_device": @(recognizer.supportsOnDeviceRecognition),
    };

    noff_emit_json(stdout_fd, noff_json_envelope(TOOL_NAME, @"status", data), compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

static int cmd_languages(int stdout_fd, BOOL compact, BOOL quiet) {
    NSSet<NSLocale *> *locales = [SFSpeechRecognizer supportedLocales];
    NSMutableArray *items = [NSMutableArray array];

    for (NSLocale *locale in locales) {
        NSString *identifier = locale.localeIdentifier;
        NSString *displayName = [[NSLocale currentLocale] localizedStringForLocaleIdentifier:identifier];
        [items addObject:@{
            @"locale": identifier,
            @"display_name": displayName ?: identifier,
        }];
    }

    // Sort by locale identifier
    [items sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"locale"] compare:b[@"locale"]];
    }];

    NSDictionary *data = @{
        @"locales": items,
        @"count": @(items.count),
    };

    noff_emit_json(stdout_fd, noff_json_envelope(TOOL_NAME, @"languages", data), compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

// The offload runs on the calling guest task, not on the app's main thread.
// Query only that task's signal set: a handler-wide abort would stop unrelated
// transcriptions. Do not consume the signal; guest exit accounting owns it.
static BOOL speech_interrupted(void) {
    if (!current || !current->sighand) return NO;
    struct sighand *sh = current->sighand;
    lock(&sh->lock);
    sigset_t_ pending = current->pending & ~current->blocked;
    unlock(&sh->lock);
    return sigset_has(pending, SIGINT_) || sigset_has(pending, SIGTERM_)
        || sigset_has(pending, SIGKILL_) || sigset_has(pending, SIGQUIT_)
        || sigset_has(pending, SIGHUP_);
}

typedef NS_ENUM(int, SpeechWait) { SpeechReady, SpeechTimedOut, SpeechStopped };
static SpeechWait speech_wait(dispatch_semaphore_t sem, NSTimeInterval seconds) {
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + seconds;
    for (;;) {
        if (speech_interrupted()) return SpeechStopped;
        NSTimeInterval left = deadline - NSProcessInfo.processInfo.systemUptime;
        if (left <= 0) return SpeechTimedOut;
        if (!dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(fmin(0.08, left) * NSEC_PER_SEC)))) {
            return speech_interrupted() ? SpeechStopped : SpeechReady;
        }
    }
}

// All capture state and optional callbacks live on the main queue. Closing a
// job is idempotent: early results, stop, permission errors, interrupted audio
// and the normal duration limit converge here, never on a stale timer.
@interface MinisSpeechJob : NSObject
@property(nonatomic, strong) AVAudioEngine *engine;
@property(nonatomic, strong) AVAudioRecorder *recorder;
@property(nonatomic, strong) NSURL *recordingURL;
@property(nonatomic, strong) SFSpeechAudioBufferRecognitionRequest *input;
@property(nonatomic, strong) SFSpeechRecognitionTask *recognition;
@property(nonatomic, strong) MinisSpeechProviderBridge *provider;
@property(nonatomic, strong) NSProgress *progress;
@property(nonatomic, strong) dispatch_semaphore_t sem;
@property(nonatomic, copy) NSString *text;
@property(nonatomic, copy) NSString *failure;
@property(nonatomic, copy) NSString *language;
@property(nonatomic, copy) NSArray *segments;
@property(nonatomic) BOOL final;
@property(nonatomic) BOOL tap;
@property(nonatomic) BOOL mic;
@property(nonatomic) BOOL closed;
- (void)stopMic;
- (void)finish;
- (void)fail:(NSString *)reason;
@end

@implementation MinisSpeechJob
- (instancetype)init {
    if ((self = [super init])) {
        _progress = [NSProgress progressWithTotalUnitCount:1];
        _sem = dispatch_semaphore_create(0);
    }
    return self;
}
- (void)stopMic {
    if (!self.mic) return;
    self.mic = NO;
    if (self.engine) noff_try_objc(^{ [self.engine stop]; });
    if (self.tap) noff_try_objc(^{ [self.engine.inputNode removeTapOnBus:0]; });
    self.tap = NO;
    if (self.input) noff_try_objc(^{ [self.input endAudio]; });
    self.input = nil;
    self.engine = nil;
    if (self.recorder) noff_try_objc(^{ [self.recorder stop]; });
    self.recorder = nil;
    [MinisSpeechProviderBridge releaseCommandMic];
}
- (void)finish {
    if (self.closed) return;
    self.closed = YES;
    [self stopMic];
    if (self.recognition) [self.recognition cancel];
    self.recognition = nil;
    [self.progress cancel];
    if (self.recordingURL) [[NSFileManager defaultManager] removeItemAtURL:self.recordingURL error:nil];
    self.recordingURL = nil;
}
- (void)fail:(NSString *)reason {
    if (self.closed) return;
    self.failure = reason;
    [self stopMic];
    dispatch_semaphore_signal(self.sem);
}
@end

static int speech_error(int fd, BOOL compact, BOOL quiet, int status, NSString *code, NSString *message) {
    noff_emit_json(fd, noff_json_error(TOOL_NAME, @"transcribe", code, message), compact, quiet);
    return status;
}

// Foundation-free policy, also exercised directly by the standalone test.
enum SpeechRoute { SpeechDeny, SpeechSystem, SpeechProvider };
static enum SpeechRoute speech_route(bool provider, bool automatic, bool localOnly,
                                     bool authorized, bool available) {
    if (provider) return localOnly ? SpeechDeny : SpeechProvider;
    if (!authorized) return SpeechDeny;
    if (available) return SpeechSystem;
    return automatic && !localOnly ? SpeechProvider : SpeechDeny;
}

static int cmd_transcribe(int argc, char **argv, int stdout_fd, BOOL compact, BOOL quiet) {
    if (NSThread.isMainThread) return speech_error(stdout_fd, compact, quiet, NOFF_EXIT_NOT_AVAILABLE,
        NOFF_ERR_NOT_AVAILABLE, @"Transcription requires a background command thread.");
    NSString *engine = noff_find_arg(argc, argv, "--engine");
    if (!noff_has_flag(argc, argv, "--engine")) engine = @"system";
    int engineFlags = 0;
    for (int i = 1; i < argc; i++) if (!strcmp(argv[i], "--engine")) engineFlags++;
    if (engineFlags > 1 || !engine || ![@[@"system", @"provider", @"auto"] containsObject:engine]) {
        return speech_error(stdout_fd, compact, quiet, NOFF_EXIT_INVALID_ARGS, NOFF_ERR_INVALID_ARGS,
                            @"--engine must be system, provider or auto.");
    }
    // Parse options
    NSString *sourceArg = noff_find_arg(argc, argv, "--source");
    if (noff_has_flag(argc, argv, "--source") && (sourceArg.length == 0 || [sourceArg hasPrefix:@"--"])) {
        NSDictionary *err = noff_json_error(TOOL_NAME, @"transcribe",
                                             NOFF_ERR_INVALID_ARGS,
                                             @"--source requires a value: mic or an audio file path.");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_INVALID_ARGS;
    }

    BOOL micSource = source_is_mic(sourceArg);
    NSString *resolvedFilePath = nil;
    if (!micSource) {
        NSString *normalized = [[sourceArg stringByTrimmingCharactersInSet:
                                 [NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
        if ([normalized isEqualToString:@"audio-file"] || [normalized isEqualToString:@"audio_file"]) {
            NSDictionary *err = noff_json_error(TOOL_NAME, @"transcribe",
                                                 NOFF_ERR_INVALID_ARGS,
                                                 @"When --source is an audio file, pass the file path directly (e.g. --source /var/minis/attachments/audio.m4a).");
            noff_emit_json(stdout_fd, err, compact, quiet);
            return NOFF_EXIT_INVALID_ARGS;
        }

        resolvedFilePath = resolved_audio_file_path(sourceArg);
        BOOL isDir = NO;
        if (!resolvedFilePath
            || ![[NSFileManager defaultManager] fileExistsAtPath:resolvedFilePath isDirectory:&isDir]
            || isDir) {
            NSDictionary *err = noff_json_error(TOOL_NAME, @"transcribe",
                                                 NOFF_ERR_INVALID_ARGS,
                                                 [NSString stringWithFormat:@"Audio file not found: %@", sourceArg ?: @"(null)"]);
            noff_emit_json(stdout_fd, err, compact, quiet);
            return NOFF_EXIT_INVALID_ARGS;
        }
    }

    NSString *durationStr = noff_find_arg(argc, argv, "--duration");
    NSTimeInterval duration = durationStr ? [durationStr doubleValue] : 10.0;
    if (!isfinite(duration) || duration <= 0) duration = 10.0;
    if (duration > 60) duration = 60.0;
    NSString *langStr = noff_find_arg(argc, argv, "--language");
    BOOL onDevice = noff_has_flag(argc, argv, "--on-device");
    BOOL useProvider = [engine isEqualToString:@"provider"];
    BOOL automatic = [engine isEqualToString:@"auto"];
    if (useProvider && speech_route(true, false, onDevice, false, false) == SpeechDeny) {
        return speech_error(stdout_fd, compact, quiet, NOFF_EXIT_INVALID_ARGS, NOFF_ERR_INVALID_ARGS,
                            @"--on-device keeps audio local and cannot be used with --engine provider.");
    }
    if ([langStr.lowercaseString isEqualToString:@"auto"]) langStr = nil;
    NSURL *sourceURL = micSource ? nil : [NSURL fileURLWithPath:resolvedFilePath];
    double fileDuration = 0;
    if (sourceURL) {
        // SFSpeechURLRecognitionRequest raises asynchronously on a missing track.
        NSNumber *regular = nil;
        [sourceURL getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil];
        if (!regular.boolValue) return speech_error(stdout_fd, compact, quiet, NOFF_EXIT_INVALID_ARGS,
                                                   NOFF_ERR_INVALID_ARGS, @"Expected a regular audio file.");
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:sourceURL options:nil];
        fileDuration = CMTimeGetSeconds(asset.duration);
        if (![asset tracksWithMediaType:AVMediaTypeAudio].count || !isfinite(fileDuration) || fileDuration <= 0) {
            return speech_error(stdout_fd, compact, quiet, NOFF_EXIT_NOT_AVAILABLE, NOFF_ERR_NOT_AVAILABLE,
                                @"Audio file contains no decodable audio track.");
        }
    }
    if (speech_interrupted()) return 130;
    SFSpeechRecognizer *recognizer = nil;
    if (!useProvider) {
        SFSpeechRecognizerAuthorizationStatus auth = SFSpeechRecognizer.authorizationStatus;
        if (auth == SFSpeechRecognizerAuthorizationStatusNotDetermined) {
            dispatch_semaphore_t permission = dispatch_semaphore_create(0);
            [SFSpeechRecognizer requestAuthorization:^(SFSpeechRecognizerAuthorizationStatus result) {
                dispatch_semaphore_signal(permission);
            }];
            if (speech_wait(permission, 30) == SpeechStopped) return 130;
            auth = SFSpeechRecognizer.authorizationStatus;
        }
        // A denial is NOT permission to upload this audio somewhere else.
        BOOL authorized = auth == SFSpeechRecognizerAuthorizationStatusAuthorized;
        if (!authorized)
            return speech_error(stdout_fd, compact, quiet, NOFF_EXIT_AUTH_DENIED, NOFF_ERR_AUTHORIZATION_DENIED,
                                @"Speech recognition not authorized. Enable Speech Recognition for Minis in Settings.");
        recognizer = langStr ? [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:langStr]]
                             : [[SFSpeechRecognizer alloc] init];
        BOOL available = recognizer.isAvailable && (!onDevice || recognizer.supportsOnDeviceRecognition);
        enum SpeechRoute route = speech_route(false, automatic, onDevice, authorized, available);
        if (route == SpeechDeny) return speech_error(stdout_fd, compact, quiet, NOFF_EXIT_NOT_AVAILABLE,
            NOFF_ERR_NOT_AVAILABLE, @"Speech recognizer not available for the specified locale or on-device requirement.");
        useProvider = route == SpeechProvider;
    }
    MinisSpeechJob *job = [MinisSpeechJob new];
    if (useProvider) {
        if (fileDuration > 600) return speech_error(stdout_fd, compact, quiet, NOFF_EXIT_INVALID_ARGS,
                                                   NOFF_ERR_INVALID_ARGS, @"Split this audio into files of at most 10 minutes. No audio was sent.");
        dispatch_sync(dispatch_get_main_queue(), ^{
            job.provider = [[MinisSpeechProviderBridge alloc] initWithSelection:YES];
        });
        if (!job.provider) return speech_error(stdout_fd, compact, quiet, NOFF_EXIT_NOT_AVAILABLE,
                                              @"no_voice_input_model", @"Configure a provider in Settings > Model Groups > Voice Input. No audio was sent.");
    }
    if (micSource) {
        AVAudioSession *session = AVAudioSession.sharedInstance;
        if (session.recordPermission == AVAudioSessionRecordPermissionUndetermined) {
            dispatch_semaphore_t permission = dispatch_semaphore_create(0);
            [session requestRecordPermission:^(BOOL allowed) { dispatch_semaphore_signal(permission); }];
            if (speech_wait(permission, 30) == SpeechStopped) return 130;
        }
        if (session.recordPermission != AVAudioSessionRecordPermissionGranted)
            return speech_error(stdout_fd, compact, quiet, NOFF_EXIT_AUTH_DENIED, NOFF_ERR_AUTHORIZATION_DENIED,
                                @"Microphone access denied. No audio was sent.");
    }
    if (speech_interrupted()) return 130;
    __weak MinisSpeechJob *weakJob = job;
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (micSource) {
            job.mic = [MinisSpeechProviderBridge acquireCommandMic];
            if (!job.mic) { [job fail:@"Microphone is unavailable or already in use."]; return; }
        }
        if (useProvider) {
            if (!micSource) return;
            NSString *name = [NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"wav"];
            job.recordingURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
            NSDictionary *settings = @{AVFormatIDKey:@(kAudioFormatLinearPCM), AVSampleRateKey:@16000,
                                      AVNumberOfChannelsKey:@1, AVLinearPCMBitDepthKey:@16};
            BOOL ok = noff_try_objc(^{
                job.recorder = [[AVAudioRecorder alloc] initWithURL:job.recordingURL settings:settings error:nil];
                if (![job.recorder recordForDuration:duration]) [job fail:@"Unable to record audio."];
            });
            if (!ok) [job fail:@"Microphone input is unavailable."];
            return;
        }
        SFSpeechRecognitionRequest *request;
        if (micSource) {
            job.input = [SFSpeechAudioBufferRecognitionRequest new];
            request = job.input;
        } else {
            request = [[SFSpeechURLRecognitionRequest alloc] initWithURL:sourceURL];
        }
        request.shouldReportPartialResults = YES;
        if (onDevice) request.requiresOnDeviceRecognition = YES;
        job.language = recognizer.locale.localeIdentifier;
        recognizer.queue = NSOperationQueue.mainQueue;
        job.recognition = [recognizer recognitionTaskWithRequest:request resultHandler:^(SFSpeechRecognitionResult *result, NSError *error) {
            MinisSpeechJob *active = weakJob;
            if (!active || active.closed || active.failure || active.final) return;
            if (error) { [active fail:error.localizedDescription ?: @"Recognition failed."]; return; }
            if (!result) return;
            active.text = result.bestTranscription.formattedString;
            NSMutableArray *segments = [NSMutableArray array];
            for (SFTranscriptionSegment *seg in result.bestTranscription.segments) {
                [segments addObject:@{@"substring":seg.substring ?: @"", @"timestamp":@(seg.timestamp),
                                      @"duration":@(seg.duration), @"confidence":@(seg.confidence)}];
            }
            active.segments = segments;
            active.final = result.isFinal;
            if (active.final) { [active stopMic]; dispatch_semaphore_signal(active.sem); }
        }];
        if (!micSource) return;
        BOOL ok = noff_try_objc(^{
            job.engine = [AVAudioEngine new];
            AVAudioInputNode *node = job.engine.inputNode;
            AVAudioFormat *format = [node inputFormatForBus:0];
            if (format.channelCount == 0 || format.sampleRate <= 0) { [job fail:@"Microphone input unavailable."]; return; }
            SFSpeechAudioBufferRecognitionRequest *input = job.input;
            [node installTapOnBus:0 bufferSize:1024 format:format block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
                [input appendAudioPCMBuffer:buffer];
            }];
            job.tap = YES;
            [job.engine prepare];
            if (![job.engine startAndReturnError:nil]) [job fail:@"Failed to start microphone input."];
        });
        if (!ok) [job fail:@"Failed to attach the microphone tap."];
    });

    SpeechWait outcome = SpeechReady;
    if (micSource) {
        NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + duration;
        for (;;) {
            NSTimeInterval left = deadline - NSProcessInfo.processInfo.systemUptime;
            if (left <= 0) { outcome = SpeechTimedOut; break; }
            outcome = speech_wait(job.sem, fmin(0.2, left));
            if (outcome != SpeechTimedOut || left <= 0.2) break;
            dispatch_sync(dispatch_get_main_queue(), ^{
                if (!job.mic) return;
                if (NSProcessInfo.processInfo.systemUptime < deadline && ([MinisSpeechProviderBridge chatHasMicrophone] ||
                    (job.engine && !job.engine.running) || (job.recorder && !job.recorder.recording)))
                    [job fail:@"Microphone interrupted. No further audio will be sent."];
            });
        }
        dispatch_sync(dispatch_get_main_queue(), ^{ [job stopMic]; });
    }
    if (outcome != SpeechStopped && !speech_interrupted()) {
        if (useProvider && (!micSource || outcome == SpeechTimedOut)) {
            dispatch_sync(dispatch_get_main_queue(), ^{
                if (job.failure) { dispatch_semaphore_signal(job.sem); return; }
                [job.provider transcribeURL:sourceURL ?: job.recordingURL language:langStr progress:job.progress
                                 completion:^(NSString *text, NSString *language, NSString *failure) {
                    MinisSpeechJob *active = weakJob;
                    if (!active || active.closed) return;
                    active.language = language;
                    active.text = text;
                    active.final = text != nil;
                    active.failure = failure;
                    dispatch_semaphore_signal(active.sem);
                }];
            });
            outcome = speech_wait(job.sem, 300);
        } else if (!useProvider && (!micSource || outcome == SpeechTimedOut)) {
            outcome = speech_wait(job.sem, micSource ? 2 : fmin(300, fmax(30, fileDuration + 20)));
        }
    } else outcome = SpeechStopped;
    if (outcome == SpeechStopped || outcome == SpeechTimedOut) [job.progress cancel];
    dispatch_sync(dispatch_get_main_queue(), ^{ [job finish]; });
    if (outcome == SpeechStopped || speech_interrupted()) return 130;
    if (!job.text && (job.failure || outcome == SpeechTimedOut)) {
        return speech_error(stdout_fd, compact, quiet, NOFF_EXIT_ERROR, NOFF_ERR_INTERNAL_ERROR,
                            job.failure ?: @"Recognition timed out before receiving results.");
    }
    NSDictionary *data = @{
        @"text":job.text ?: @"", @"segments":job.segments ?: @[],
        @"locale":job.language ?: langStr ?: @"unknown", @"is_final":@(job.final),
        @"source":micSource ? @"mic" : sourceArg, @"source_type":micSource ? @"mic" : @"audio_file",
        @"duration_seconds":@(micSource ? duration : 0), @"on_device":@(onDevice),
        @"engine_requested":engine, @"engine_used":useProvider ? @"provider" : @"system",
    };
    noff_emit_json(stdout_fd, noff_json_envelope(TOOL_NAME, @"transcribe", data), compact, quiet);
    return NOFF_EXIT_SUCCESS;
}

static int speech_handler(int argc, char **argv,
                           int stdin_fd, int stdout_fd, int stderr_fd) {
    if (noff_has_flag(argc, argv, "--help") || noff_has_flag(argc, argv, "-h")) {
        noff_emit_help(stderr_fd, HELP_TEXT);
        return NOFF_EXIT_SUCCESS;
    }

    BOOL compact = noff_has_flag(argc, argv, "--compact");
    BOOL quiet = noff_has_flag(argc, argv, "-q") || noff_has_flag(argc, argv, "--quiet");

    NSString *subcmd = noff_get_subcommand(argc, argv);
    if (!subcmd) {
        noff_emit_help(stderr_fd, HELP_TEXT);
        NSDictionary *err = noff_json_error(TOOL_NAME, @"unknown",
                                             NOFF_ERR_INVALID_ARGS,
                                             @"No command specified. Use --help for usage.");
        noff_emit_json(stdout_fd, err, compact, quiet);
        return NOFF_EXIT_INVALID_ARGS;
    }

    if ([subcmd isEqualToString:@"transcribe"]) {
        return cmd_transcribe(argc, argv, stdout_fd, compact, quiet);
    } else if ([subcmd isEqualToString:@"languages"]) {
        return cmd_languages(stdout_fd, compact, quiet);
    } else if ([subcmd isEqualToString:@"status"]) {
        return cmd_status(stdout_fd, compact, quiet);
    }

    noff_emit_help(stderr_fd, HELP_TEXT);
    NSDictionary *err = noff_json_error(TOOL_NAME, subcmd,
                                         NOFF_ERR_INVALID_ARGS,
                                         [NSString stringWithFormat:@"Unknown command '%@'. Valid commands: transcribe, languages, status. Use --help for details.", subcmd]);
    noff_emit_json(stdout_fd, err, compact, quiet);
    return NOFF_EXIT_INVALID_ARGS;
}

void speech_offload_register(void) {
    int err = native_offload_add_handler("apple-speech", speech_handler);
    if (err == 0) {
        noff_ensure_guest_stub("/usr/local/bin/apple-speech");
        NSLog(@"NativeOffloads: apple-speech handler registered");
    } else {
        NSLog(@"NativeOffloads: failed to register apple-speech handler (err=%d)", err);
    }
}
