//
//  KernelAutoBoot.swift
//  Minis - iSH
//
//  [T-aojit-autoboot] Make the guest kernel start itself when a page that needs
//  it asks, instead of telling the user to go open a terminal first.
//
//  History: both AOJIT actions began with
//
//      guard ISHKernel.shared.isBooted else {
//          fixError = AppLocalized("The Shell Container is not running yet. Open the terminal once, then try again.")
//          return
//      }
//
//  That is a correct precondition and a wrong user experience: apk only exists
//  inside the guest, so "install this package" genuinely needs a booted kernel,
//  but the user has no way to know that opening Rootfs Management and tapping
//  install does not count as "opening the terminal once". On a real device the
//  python3 row simply refused with that red line, and every AOJIT install step
//  was gated behind an unrelated trip to the terminal.
//
//  What this adds: one shared "bring the kernel up if it is not" that is safe to
//  call from any page, and that performs exactly the same post-boot wiring the
//  chat path does. The chat path lives in `AIChatViewModel.ensureKernelBooted()`
//  and does more than boot — it also installs the fakefs change tracker, the
//  per-session path hook and the default mount overlay. Skipping those would
//  leave a kernel that is "up" but not wired for sessions, so this helper
//  mirrors them deliberately; a boot triggered from AOJIT must not be a
//  second-class boot.
//
//  Constraints honoured:
//    * the boot runs on `KernelBootThread`'s dedicated, never-reused thread
//      (iSH pins thread-local state to init's host thread; this must not be a
//      `Task.detached` or GCD queue),
//    * install + boot + wiring happen under `RootfsManager.withLifecycleLock`,
//      so a chat or terminal booting at the same moment joins the same outcome
//      rather than starting a second kernel,
//    * RootFS maintenance mode is checked BEFORE consuming the boot thread's
//      one-shot outcome (and again under the lock), because a boot during
//      maintenance would write to a rootfs the user is about to reset,
//    * the caller gets the outcome on the main actor and never blocks.
//

import Foundation

/// Outcome of an "is the guest kernel up? if not, bring it up" request.
enum KernelAutoBootOutcome {
    /// Already booted, or the boot just succeeded.
    case booted
    /// Could not boot; the string is user-presentable and already localized.
    case failed(String)
    /// RootFS maintenance owns the root filesystem right now.
    case maintenance
}

enum KernelAutoBoot {
    private static let log = AppLogger(category: "KernelAutoBoot")

    /// True while a boot is in flight (including one another surface started),
    /// so a page can show "Starting the Shell Container…" instead of arming a
    /// second request.
    static var isStarting: Bool { KernelBootThread.isRunning }

    /// Bring the guest kernel up if it is not already, then call `completion`
    /// on the main actor with exactly one outcome.
    static func ensureBooted(reason: String,
                             completion: @escaping @MainActor (KernelAutoBootOutcome) -> Void) {
        // Native boot alone does not guarantee that post-boot wiring finished
        // or that the original mount is still valid. Join the shared result.
        // 维护状态是临时门禁，不得将其固化为启动线程的最终失败结果。
        guard !RootfsMaintenanceState.shared.isActive else {
            Task { @MainActor in completion(.maintenance) }
            return
        }
        log.info("[KernelAutoBoot] request (\(reason)); booting on the dedicated boot thread")
        KernelBootThread.perform(work: {
            return RootfsManager.shared.withLifecycleLock { () -> KernelBootOutcome in
                // 维护可能在入口检查后、生命周期锁内再次生效；该结果可重试。
                guard !RootfsMaintenanceState.shared.isActive else {
                    return .retryable("maintenance")
                }
                let bootStart = CFAbsoluteTimeGetCurrent()
                do {
                    // Another surface may have won the race between our check
                    // and the lock; joining is free and correct.
                    if !ISHKernel.shared.isBooted {
                        try RootfsManager.shared.installIfNeeded()
                        let rootPath = RootfsManager.shared.rootfsPath.path
                        let err = ISHKernel.shared.boot(withRootPath: rootPath)
                        if err < 0 {
                            return .failed("Kernel boot failed: \(err)")
                        }
                        // Same post-boot wiring as the chat path, and it has to
                        // happen AFTER boot:
                        //  * the fakefs change events only exist once the kernel
                        //    created its dispatch source, and the tracker must be
                        //    registered before the first realfs op;
                        //  * the path hook must be in place before any session
                        //    task spawns, so the first /var/minis/* access
                        //    already routes correctly.
                        //
                        // `installSessionFileChangeTracker` is a file-scope free
                        // function in Agent/Sync/V2/SessionFileChangeTracker.swift,
                        // NOT a RootfsManager method — qualify nothing.
                        installSessionFileChangeTracker(kernel: ISHKernel.shared)
                        MinisFsRouter.shared.installHook()
                        // [FEAT-minis-fileguard] Install the delete guard before
                        // any guest command can run: from here on, fakefs asks
                        // before it unlinks/rmdirs/renames-over in a protected
                        // folder. Rebuild the switch table first so the very
                        // first delete already honours the user's settings.
                        FileDeletionGuard.shared.reloadConfiguration()
                        FileGuardBridge.installSafely()
                    }
                    RootfsManager.shared.applyDefaultMountOverlay()
                    let elapsed = (CFAbsoluteTimeGetCurrent() - bootStart) * 1000
                    log.info("[KernelAutoBoot] boot+wiring \(String(format: "%.1f", elapsed))ms")
                    return .booted
                } catch {
                    return .failed(error.localizedDescription)
                }
            }
        }, completion: { outcome in
            switch outcome {
            case .booted:
                log.info("[KernelAutoBoot] booted (\(reason))")
                completion(.booted)
            case .failed(let message):
                // The terminal shows this in its own transcript; a settings page
                // has to surface it as the row's error text instead.
                log.error("[KernelAutoBoot] failed (\(reason)): \(message)")
                completion(.failed(message))
            case .retryable(let message):
                log.info("[KernelAutoBoot] retryable (\(reason)): \(message)")
                completion(.maintenance)
            }
        })
    }
}
