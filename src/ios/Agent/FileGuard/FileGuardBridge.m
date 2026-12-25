//
//  FileGuardBridge.m
//  MinisApp
//
//  [FEAT-minis-fileguard] The C ↔ Swift trampoline. iSH calls
//  `fakefs_file_guard_hook_t` (deps/ish/fs/fake.c) on the guest thread that
//  issued unlink/rmdir/rename-onto-existing or (R19.4) a write-intent open /
//  truncate of an existing file; this file turns that into
//  `[FileGuardHook evaluate…]` and returns the verdict (0 allow, 1 allow as
//  protected, 2 deny -> EPERM).
//
//  Why Objective-C and not a Swift closure: the hook is a plain C function
//  pointer with no context argument and no block support, and Swift cannot
//  expose a @convention(c) function that captures. A file-scope C function
//  here bridges to the Swift singleton (exposed through the generated
//  Minis-Swift.h), keeping the Swift side unit-testable and the iSH header
//  free of Objective-C.
//
//  Threading: this runs on an iSH worker thread and MAY BLOCK for as long as
//  the user takes to answer. That is exactly what fakefs_unlink expects: the
//  guest process is stopped until the user decides. No Swift concurrency, no
//  actor hop — a direct synchronous call.
//

#import "FileGuardBridge.h"
#import "Minis-Swift.h"

#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>

// iSH internal header. ISH_INTERNAL is defined for this target in
// project.pbxproj (the same define ISHKernel.m needs for fs/fake.h).
#include "ish/fs/fake.h"

static _Atomic(bool) gFileGuardInstalled = false;
static _Atomic(uint64_t) gFileGuardHookCalls = 0;

// [R19.5] Returns a verdict: 0 = allow (not protected), 1 = allow as a
// protected target (recovery copy saved), 2 = deny (syscall gets EPERM).
static int minis_file_guard_hook(const char *guest_path,
                                 const char *host_abs,
                                 int op,
                                 bool is_dir,
                                 uint64_t fs_context) {
    if (guest_path == NULL)
        return 0;   // nothing to protect
    atomic_fetch_add_explicit(&gFileGuardHookCalls, 1, memory_order_relaxed);
    @autoreleasepool {
        NSString *guest = [NSString stringWithUTF8String:guest_path];
        if (guest == nil)
            return 0;   // not valid UTF-8: not one of our paths
        NSString *host = @"";
        if (host_abs != NULL && host_abs[0] != '\0') {
            NSString *h = [NSString stringWithUTF8String:host_abs];
            if (h != nil) host = h;
        }
        // Map the C op code onto the Swift enum. op comes from fake.h
        // (FAKEFS_GUARD_*); 1=unlink, 2=rmdir, 3=replace, 4=write (open for
        // writing an existing file), 5=truncate (truncate(2)). Unknown codes
        // are allowed by FileGuardHook (never block what we do not understand).
        NSInteger verdict = [FileGuardHook evaluateWithGuestPath:guest
                                                        hostPath:host
                                                              op:op
                                                     isDirectory:is_dir ? YES : NO
                                                       fsContext:fs_context];
        return (int)verdict;
    }
}

@implementation FileGuardBridge

+ (void)installSafely {
    if (atomic_load_explicit(&gFileGuardInstalled, memory_order_acquire))
        return;
    fakefs_set_file_guard_hook(minis_file_guard_hook);
    atomic_store_explicit(&gFileGuardInstalled, true, memory_order_release);
    NSLog(@"[FileGuard] file-guard hook (delete / replace / write / truncate) installed into iSH fakefs");
}

+ (BOOL)isInstalled {
    return atomic_load_explicit(&gFileGuardInstalled, memory_order_acquire);
}

+ (NSUInteger)hookCallCount {
    return (NSUInteger)atomic_load_explicit(&gFileGuardHookCalls, memory_order_relaxed);
}

// [R19.6] Hand the protected host roots to fakefs for its hard-link alias
// index. `fakefs_file_guard_set_protected_roots` copies the array and its
// strings, so the temporary C buffer below is released right after the call.
+ (void)setProtectedRoots:(NSArray<NSString *> *)roots {
    NSUInteger count = roots == nil ? 0 : roots.count;
    if (count == 0) {
        fakefs_file_guard_set_protected_roots(NULL, 0);
        return;
    }
    const char **paths = calloc(count, sizeof(const char *));
    if (paths == NULL)
        return;
    int n = 0;
    for (NSString *root in roots) {
        if (![root isKindOfClass:[NSString class]])
            continue;
        const char *c = root.UTF8String;
        if (c == NULL || c[0] != '/')
            continue;
        paths[n++] = c;
    }
    fakefs_file_guard_set_protected_roots(paths, n);
    free(paths);
}

@end
