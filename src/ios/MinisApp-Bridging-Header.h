//
//  MinisApp-Bridging-Header.h
//  MinisApp
//
//  Bridging header for importing C code into Swift
//

#ifndef MinisApp_Bridging_Header_h
#define MinisApp_Bridging_Header_h

// CommonCrypto: PBKDF2 for the backup passphrase KDF (BackupCrypto.swift).
// CryptoKit has no PBKDF2 and the SDK ships no Argon2, so this is the
// dependency-free path sanctioned by docs/backup-restore-design.md §5.2.
#import <CommonCrypto/CommonKeyDerivation.h>

// iSH umbrella header (includes all necessary headers)
#include "ish/ish.h"

// Additional headers not in umbrella
#include "fs/devices.h"

// ISH Kernel Wrapper
#import "ISHKernel.h"

// ISH Shell Executor (pipe-based process execution)
#import "ISHShellExecutor.h"

// [FEAT-minis-fileguard] Installs the delete guard into the iSH fakefs layer
// (deps/ish/fs/fake.c). FileGuardBridge.m owns the C trampoline and calls the
// Swift `FileGuardHook` through Minis-Swift.h. Quoted include is resolved
// relative to THIS file (src/ios/), so the header needs no PBX header-map entry.
#import "Agent/FileGuard/FileGuardBridge.h"

// Native Offloads (native offload handlers for iSH commands)
#import "FFmpegOffload.h"
#import "NativeOffloadUtils.h"
#import "CalendarOffload.h"
#import "LocationOffload.h"
#import "WeatherOffload.h"
#import "VisionOffload.h"
#import "OpenOffload.h"
#import "ClipboardOffload.h"
#import "AlarmOffload.h"
// [FEAT-261018-12] `minis-bonjour`: the Bonjour / AWDL bridge's handler
// registration. The work itself is in NativeOffloads/PeerBridge.swift.
#import "BonjourOffload.h"

// Auto Touch (debug-only simulated touch/scroll/input)
#import "AutoTouch.h"

// Hang Detector (main-thread hang detector with stack capture).
// Available in both Debug and Release; runtime-gated by HangDetector +start.
#import "HangDetector.h"

// Signal/exception handler — captures crash stacks to disk for next-launch report.
#import "CrashSignalHandler.h"
#import "CrashBreadcrumbs.h"

// Safe KVC wrapper — @try/@catch for private WebKit preference keys.
#import "SafeKVCSetTrue.h"

// NSFileHandle write wrapper that catches NSException (avoids process abort
// when the reader thread hits a closed pipe / invalid fd / full disk).
#import "FileHandleSafeWrite.h"
#import "ObjCExceptionCatcher.h"

// Reentrancy guard for -[NSTextContainer setSize:] to prevent TextKit1
// fillLayoutHole storms (0x8BADF00D scene-update watchdog).
#import "NSTextContainerSetSizeGuard.h"

// CppJieba Chinese word segmentation (ObjC++ wrapper)
#import "JiebaWrapper.h"

// Settings > Network (src/ios/Agent/Network): diagnostic C entry points and the
// transparent-forwarding selectors this fork's iSH does not carry. Both are
// record-only / no-op shims; see their headers for what is lost.
#import "MinisDiagShim.h"
#import "ISHKernel+TransparentNetShim.h"

#endif /* MinisApp_Bridging_Header_h */

// rclone static library (deps/frameworks/Rclone.xcframework) — see RcloneBridge.swift
#import "librclone.h"
