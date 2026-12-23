//
//  FileGuardBridge.h
//  MinisApp
//
//  [FEAT-minis-fileguard] Installs the delete guard into the iSH fork's file
//  system layer (deps/ish/fs/fake.c, fakefs_set_file_guard_hook). The C hook is
//  called on a guest thread immediately before unlink / rmdir / rename-onto-
//  existing, and blocks that thread until the Swift side answers.
//
//  Public surface used from Swift:
//    FileGuardBridge.installSafely()   — install once, at boot.
//    FileGuardBridge.isInstalled       — diagnostics / tests.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FileGuardBridge : NSObject

/// Install the hook. Idempotent; call once the iSH kernel has booted (the
/// hook is consulted by fakefs, so it must exist before any guest command can
/// delete something).
+ (void)installSafely;

/// YES once the hook is installed.
+ (BOOL)isInstalled;

/// Diagnostics: how many times the hook was entered (any decision).
+ (NSUInteger)hookCallCount;

@end

NS_ASSUME_NONNULL_END
