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
//    FileGuardBridge.setProtectedRoots(_:) — [R19.6] report the protected host
//      roots to fakefs so its hard-link alias index (st_dev, st_ino) can catch
//      writes through an unprotected alias of a file inside a protected root.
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

/// [R19.6] Register the host absolute paths of the currently protected
/// folders with fakefs (`fakefs_file_guard_set_protected_roots`). Pass an
/// empty array to clear. The C side copies the strings.
+ (void)setProtectedRoots:(NSArray<NSString *> *)roots;

@end

NS_ASSUME_NONNULL_END
