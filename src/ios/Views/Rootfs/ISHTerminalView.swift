//
//  ISHTerminalView.swift
//  MinisApp
//
//  Terminal view for iSH shell interaction
//

import SwiftUI
import UIKit

struct ISHTerminalView: View {
    var sessionId: String? = nil
    var showCloseButton: Bool = false
    var initCommand: String? = nil

    @Environment(\.presentationMode) private var presentationMode
    @StateObject private var viewModel = ISHTerminalViewModel()
    @State private var showFileBrowser = false
    @State private var showRootfsManagement = false
    @State private var ctrlActive = false
    @State private var keyboardActive = true
    /// Whether the software keyboard is currently visible (separate from first
    /// responder state). On Mac Catalyst or iPad with external keyboard, the
    /// software keyboard can be hidden while the input view remains first
    /// responder and continues to receive hardware key events.
    @State private var softwareKeyboardVisible = false
    /// URL captured from an OSC `MinisOpenURL` marker emitted by
    /// /usr/local/bin/minis-open — presented in an in-app WKWebView sheet.
    @State private var linkPreviewURL: URL?
    /// Track whether a sheet is presented so we can resign first responder
    /// and stop fighting with text fields inside the sheet.
    private var isSheetPresented: Bool { showFileBrowser || showRootfsManagement }

    var body: some View {
        ZStack {
            TerminalCanvasView(
                emulator: viewModel.emulator,
                onResize: { cols, rows in
                    viewModel.handleResize(cols: cols, rows: rows)
                },
                onPaste: { data in
                    viewModel.sendInput(data)
                },
                onTap: {
                    // Toggle the keyboard. Mirrors TerminalKeyboardAccessory's
                    // Show/Hide button: if visible, hide; if hidden but input
                    // view is still first responder (external keyboard / user
                    // swiped it away), toggle off-then-on to force a fresh
                    // becomeFirstResponder cycle; otherwise just activate.
                    if softwareKeyboardVisible {
                        keyboardActive = false
                    } else if keyboardActive {
                        keyboardActive = false
                        DispatchQueue.main.async { keyboardActive = true }
                    } else {
                        keyboardActive = true
                    }
                },
                onDoubleTap: {
                    viewModel.sendInput(Data([0x09]))
                }
            )

            // Invisible keyboard input capture
            TerminalInputView(
                onInput: { data in viewModel.sendInput(data) },
                applicationCursorKeys: viewModel.emulator.applicationCursorKeys,
                isActive: $keyboardActive,
                ctrlActive: $ctrlActive,
                isTerminalVisible: !isSheetPresented
            )
            .frame(width: 1, height: 1)
            .opacity(0)
        }
        // Terminal fills the full screen — keyboard floats on top.
        // This prevents bounds changes from triggering terminal resize (SIGWINCH).
        .ignoresSafeArea(.keyboard)
        // Accessory bar is pinned above the keyboard via safeAreaInset.
        // It moves with the keyboard but does NOT affect the terminal's frame.
        .compatSafeAreaInset(edge: .bottom, spacing: 0) {
            TerminalKeyboardAccessory(
                onInput: { data in viewModel.sendInput(data) },
                ctrlActive: $ctrlActive,
                onShowFileBrowser: { showFileBrowser = true },
                onShowRootfsManagement: { showRootfsManagement = true },
                keyboardActive: $keyboardActive,
                softwareKeyboardVisible: softwareKeyboardVisible,
                onPaste: {
                    guard let text = UIPasteboard.general.string, !text.isEmpty,
                          let data = text.data(using: .utf8) else { return }
                    viewModel.sendInput(data)
                }
            )
        }
        .background(Color.black)
        .navigationTitle(LKey("Minis Pro Shell"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarLeading) {
                if showCloseButton {
                    Button { presentationMode.wrappedValue.dismiss() } label: {
                        Image(systemName: CompatSymbol.resolve("xmark"))
                    }
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    viewModel.clearScreen()
                } label: {
                    Image(systemName: CompatSymbol.resolve("paintbrush"))
                }
            }
        }
        .onAppear {
            viewModel.startShell(sessionId: sessionId, initCommand: initCommand)
            // Claim the broker so AIChatView (which sits beneath our
            // fullScreenCover) stops presenting web URLs on top — otherwise
            // its .sheet(item: $safariURL) tries to present while the
            // fullScreenCover is up, SwiftUI dismisses the terminal to make
            // room for the sheet, and the user sees "terminal closes,
            // browser opens, loading forever". Cleared in .onDisappear.
            MinisOpenURLBroker.shared.terminalVisible = true
        }
        .onDisappear {
            MinisOpenURLBroker.shared.terminalVisible = false
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { note in
            let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .zero
            TerminalRedrawLog.log("keyboardWillShow endFrame=\(end) active=\(keyboardActive)")
            softwareKeyboardVisible = true
            if !isSheetPresented {
                keyboardActive = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            TerminalRedrawLog.log("keyboardWillHide active=\(keyboardActive)")
            softwareKeyboardVisible = false
            // Do NOT set keyboardActive = false here. On Mac Catalyst and
            // iPad with external keyboard, the software keyboard is hidden
            // but the TerminalKeyInputView must remain first responder to
            // receive hardware key events. Resigning first responder here
            // would break all keyboard input for interactive programs like
            // `gh auth login`, `read`, vim, etc.
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if !isSheetPresented {
                keyboardActive = true
            }
        }
        .sheet(isPresented: $showFileBrowser) {
            CompatNavigationStack {
                FileBrowserView()
            }
        }
        .sheet(isPresented: $showRootfsManagement) {
            CompatNavigationStack {
                RootfsManagementView()
            }
        }
        // In-app WKWebView preview for URLs emitted by `minis-open` via
        // the OSC 1337 MinisOpenURL marker. `TerminalEmulator` parses the
        // marker and forwards the URL through `MinisOpenURLBroker`.
        // `.dropFirst()` skips the broker's current value on first attach
        // so a stale URL from an earlier session isn't re-presented.
        .onReceive(MinisOpenURLBroker.shared.$pendingURL.dropFirst().compactMap { $0 }) { url in
            // Only web schemes are routed here — minis:// resource
            // previews need AIChatView's `handleMinisURLTap` and aren't
            // reachable from the standalone terminal. Consume either way
            // so the broker doesn't leak a stale pendingURL back to chat
            // on next attach.
            if MinisOpenURLBroker.isWebScheme(url.scheme),
               linkPreviewURL?.absoluteString != url.absoluteString {
                linkPreviewURL = url
            }
            MinisOpenURLBroker.shared.consume()
        }
        .sheet(item: $linkPreviewURL) { url in
            // Reuse the exact same preview the AIChat markdown-link tap
            // uses — `MinisLinkPreviewView` with its toolbar (reload /
            // stop / Safari / share / expand to fullscreen). The underlying
            // `WebViewHolder` reads the user's Browser Settings UA and
            // shares the global process pool, so cookies / HSTS state /
            // user agent match the rest of the app. `browserPool: nil`
            // is fine — the preview view doesn't actually use it.
            MinisLinkPreviewView(url: url, browserPool: nil)
        }
    }
}

// MARK: - View Model

class ISHTerminalViewModel: ObservableObject {
    let emulator = TerminalEmulator()
    private let logger = AppLogger(category: "ISHTerminalViewModel")

    private var isShellStarted = false

    /// Monotonic token used to detect whether the currently installed global
    /// outputCallback still belongs to this VM instance. See `installedCallbackGeneration`.
    private static var generationCounter: Int = 0
    private static let generationLock = NSLock()
    private static var currentOwnerGeneration: Int = 0
    /// The generation this VM installed when it last called setupOutputCallback.
    /// Used by deinit to avoid clobbering a newer VM's callback during async teardown.
    private var myGeneration: Int = 0

    init() {
        // NOTE: Do NOT install outputCallback here. On iOS 16, SwiftUI may init
        // a provisional @StateObject that it later discards (e.g. during a
        // fullScreenCover body re-evaluation). If we captured self in the C
        // callback here, the captured [weak self] goes nil once SwiftUI drops
        // the provisional VM, and all TTY output is silently discarded — the
        // terminal stays black forever. Install from startShell() (onAppear)
        // instead, by which point @StateObject has committed to storage.
    }

    deinit {
        // Only clear the global callback if WE are the current owner. A newer
        // VM may have taken ownership already — in that case clearing it would
        // strand the new VM with no callback and cause the "second open hangs"
        // bug. Swift ARC runs deinit asynchronously, so it is common for an
        // old VM's deinit to land AFTER a new VM has already installed its
        // own callback in startShell().
        Self.generationLock.lock()
        let owner = Self.currentOwnerGeneration
        Self.generationLock.unlock()
        if owner == myGeneration && myGeneration != 0 {
            ISHKernel.shared.outputCallback = nil
        }
    }

    private func setupOutputCallback() {
        // Capture the emulator strongly — NOT self. The closure stays valid
        // independent of VM lifetime; deinit clears it only if we still own
        // the global slot.
        let emulator = self.emulator
        Self.generationLock.lock()
        Self.generationCounter += 1
        let gen = Self.generationCounter
        Self.currentOwnerGeneration = gen
        Self.generationLock.unlock()
        myGeneration = gen

        // Coalesce TTY output bursts with bounded, time-sliced draining. Never
        // feed the whole pending buffer in one main-queue turn: large output
        // must yield to touch/keyboard events while preserving byte order.
        //
        // [R19.5 E4] The staging buffer copies bytes into its front memory
        // window on append and spills/prefetches on a private serial I/O queue;
        // this callback and the drain below never touch the disk. The spool is
        // hard-capped per terminal (diskLimit) and drops+counts the oldest
        // spooled bytes if a flood outruns the main-thread drain (blocking here
        // would deadlock, because the drain also runs on main).
        //
        // [R19.6 E4] Producer backpressure now lives one layer below, in the
        // iSH TTY driver: `ish_tty_write` hands bytes to a bounded queue
        // (ISHTTYOutputQueue.h) and guest writers on their own worker threads
        // block there until the main-queue drain frees space. This callback is
        // still delivered on the main queue (never blocks) and remains the
        // second, hard 64 MiB safety boundary + drop marker.
        let pendingLock = NSLock()
        var drainScheduled = false
        // Capture the logger, not `self`: the global callback must stay valid
        // independently of the VM lifetime (deinit clears it only if we still
        // own the slot), and the ready handler must not retain the VM.
        let outputLog = self.logger
        let backpressure = TerminalOutputBackpressure()
        let outputBuffer = TerminalOutputStagingBuffer(memoryLimit: backpressure.highWatermark,
                                                       sliceBytes: backpressure.sliceBytes,
                                                       diskLimit: backpressure.diskLimit)
        func scheduleDrain(_ buffer: TerminalOutputStagingBuffer) {
            pendingLock.lock()
            guard !drainScheduled else { pendingLock.unlock(); return }
            drainScheduled = true
            pendingLock.unlock()
            DispatchQueue.main.async {
                pendingLock.lock()
                drainScheduled = false
                let slice = buffer.nextReadySlice()
                let readFailed = buffer.didLastReadFail
                let remaining = buffer.bufferedByteCount
                pendingLock.unlock()
                if readFailed {
                    outputLog.error("[Terminal] output spill read failed; queued bytes retained for retry")
                    return
                }
                if !slice.isEmpty { emulator.feed(slice) }
                // A non-empty slice re-yields one main turn so touch/keyboard
                // events interleave. An empty slice while bytes remain means
                // the background I/O queue is still preparing read-ahead; its
                // ready handler schedules the next drain when data lands.
                if remaining > 0 && !slice.isEmpty { scheduleDrain(buffer) }
            }
        }
        outputBuffer.setReadyHandler { [weak outputBuffer] in
            guard let outputBuffer else { return }
            scheduleDrain(outputBuffer)
        }
        ISHKernel.shared.outputCallback = { (data: Data) in
            pendingLock.lock()
            let droppedBefore = outputBuffer.droppedByteCount
            let spillFailed = outputBuffer.append(data)
            let writeFailed = outputBuffer.didLastWriteFail
            let droppedNow = outputBuffer.droppedByteCount - droppedBefore
            let shouldSchedule = backpressure.shouldSchedule(
                bufferedBytes: outputBuffer.bufferedByteCount, drainScheduled: drainScheduled)
            pendingLock.unlock()
            if droppedNow > 0 {
                outputLog.error("[Terminal] output backlog exceeded \(backpressure.diskLimit) bytes; dropped \(droppedNow) oldest spooled bytes (total dropped=\(outputBuffer.droppedByteCount))")
            }
            if spillFailed || writeFailed {
                outputLog.error("[Terminal] output spill failed; retaining queued bytes in fallback memory")
            }
            if shouldSchedule { scheduleDrain(outputBuffer) }
        }
        // Wire up the terminal → TTY response path so the emulator can reply
        // to queries like DSR (ESC[6n → ESC[row;colR). Without this, programs
        // that query cursor position (e.g. Go's survey library used by gh) will
        // block forever waiting for the response.
        emulator.onResponse = { [weak self] data in
            self?.sendInput(data)
        }
    }

    func startShell(sessionId: String? = nil, initCommand: String? = nil) {
        // Always (re)install the output callback first. This is safe to call
        // multiple times — each call overwrites the previous global closure.
        // Doing it here instead of in init() avoids the iOS 16 @StateObject
        // churn problem where a provisional VM installs a callback that
        // immediately becomes orphaned when SwiftUI discards the VM.
        setupOutputCallback()

        guard !isShellStarted else { return }
        isShellStarted = true

        guard !RootfsMaintenanceState.shared.isActive else {
            isShellStarted = false
            let message = "\r\n" + AppLocalized("Linux is not started in RootFS maintenance mode. Open Rootfs Management to finish maintenance or exit the mode.") + "\r\n"
            if let data = message.data(using: .utf8) { emulator.feed(data) }
            return
        }

        let totalStart = CFAbsoluteTimeGetCurrent()

        // [T-rootfs-reset-terminal-crash] If the rootfs was reset while the
        // kernel was already booted this session, the kernel's fakefs is mounted
        // against a deleted data/ + meta.db tree. It cannot be re-mounted or
        // un-booted in-process (become_first_process() is irreversible), so
        // reusing it here — the isBooted branch below skips install+boot — drives
        // executeCommand against freed/deleted state and crashes. Refuse to start
        // and tell the user to relaunch, which triggers a fresh install+boot.
        if ISHKernel.shared.isBooted && RootfsManager.shared.didResetWhileBooted {
            isShellStarted = false
            logger.warning("[StartShell] rootfs was reset this session; refusing to reuse stale kernel mount")
            let msg = "\r\n" + AppLocalized("The Linux environment was reset. Please restart the app to reinstall it before using the terminal.") + "\r\n"
            if let data = msg.data(using: .utf8) {
                emulator.feed(data)
            }
            return
        }

        // Boot kernel if needed
        //
        // [T-kernel-boot-off-main] `startShell` runs from `.onAppear`, i.e. on
        // the main thread inside a CATransaction commit. The install + boot
        // below is a long, fully synchronous native routine (fakefs mount_root,
        // become_first_process, device nodes, rootfs overlay, DNS, governor,
        // TTY/stdio), so doing it inline blocks the main thread for as long as
        // it takes — a scene-update watchdog kill once it passes 10 s, and
        // always a frozen first frame. Hand it to the dedicated boot thread and
        // resume here once it reports back; `kernelStatus`-style state is not
        // involved because the terminal owns its own start sequence.
        if !ISHKernel.shared.isBooted {
            logger.info("[StartShell] booting the kernel on the dedicated boot thread")
            // `logger` is an instance property, so a non-escaping closure that
            // only needs it is cleaner without capturing `self` at all.
            let bootLog = logger
            KernelBootThread.perform(work: {
                // [R19.6 E3] RootFS install/unpack + kernel boot is heavy
                // fileDecode work on this dedicated host thread (never the main
                // thread and never a Swift-concurrency cooperative thread).
                // Hold the foreground fileDecode lease across the lifecycle
                // lock (lease -> lock order matches the RootFS view-model
                // unpack closures, which take a background lease then the same
                // lock), so boot unpacking cannot overlap a background unpack
                // and cannot compete with foreground decoding.
                let lease = HeavyResourceScheduler.acquireBlocking(.fileDecode, priority: 5)
                defer { HeavyResourceScheduler.releaseBlocking(lease) }
                return RootfsManager.shared.withLifecycleLock {
                    guard !RootfsMaintenanceState.shared.isActive else {
                        return .retryable("maintenance")
                    }
                    // Recheck under the shared gate: another terminal/chat may
                    // have won the boot race after the UI's earlier check.
                    if ISHKernel.shared.isBooted { return .booted }
                    let installStart = CFAbsoluteTimeGetCurrent()
                    do {
                        try RootfsManager.shared.installIfNeeded()
                        bootLog.info("[StartShell] installIfNeeded: \(String(format: "%.1f", (CFAbsoluteTimeGetCurrent() - installStart) * 1000))ms")
                    } catch {
                        return .failed("Failed to install rootfs: \(error.localizedDescription)")
                    }

                    let bootStart = CFAbsoluteTimeGetCurrent()
                    let rootPath = RootfsManager.shared.rootfsPath.path
                    let err = ISHKernel.shared.boot(withRootPath: rootPath)
                    bootLog.info("[StartShell] boot: \(String(format: "%.1f", (CFAbsoluteTimeGetCurrent() - bootStart) * 1000))ms")
                    if err < 0 {
                        return .failed("Failed to boot kernel: \(err)")
                    }
                    return .booted
                }
            }, completion: { [weak self] outcome in
                guard let self else { return }
                if case .failed(let message) = outcome {
                    if let data = (message + "\r\n").data(using: .utf8) {
                        self.emulator.feed(data)
                    }
                    self.isShellStarted = false
                    return
                }
                if case .retryable = outcome {
                    // 维护态竞态尚未启动内核；保持终端可在维护退出后重新启动。
                    self.isShellStarted = false
                    return
                }
                self.finishKernelStart(totalStart: totalStart,
                                       sessionId: sessionId,
                                       initCommand: initCommand)
            })
            return
        }

        logger.info("[StartShell] kernel already booted, skipping install+boot")
        finishKernelStart(totalStart: totalStart, sessionId: sessionId, initCommand: initCommand)
    }

    /// The half of `startShell` that runs once the kernel is booted: rootfs
    /// overlay, mirror auto-detect, the session mount and then the shell.
    ///
    /// Split out for [T-kernel-boot-off-main] so the boot can complete off the
    /// main thread instead of being run inline from `.onAppear`.
    private func finishKernelStart(totalStart: CFAbsoluteTime,
                                   sessionId: String?,
                                   initCommand: String?) {
        // [T-kernel-boot-off-main] The bundle overlay copies ~19 files and
        // writes a meta.db row for each. Small, but it is pure filesystem work
        // that has no business running inside the `.onAppear` transaction, so
        // it goes to a background queue and the shell start resumes on the main
        // actor afterwards. Nothing below depends on iSH's thread-local
        // `current`, so any queue is safe.
        let overlayStart = CFAbsoluteTimeGetCurrent()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            RootfsManager.shared.applyDefaultMountOverlay()
            let elapsed = (CFAbsoluteTimeGetCurrent() - overlayStart) * 1000
            Task { @MainActor in
                guard let self else { return }
                self.logger.info("[StartShell] applyDefaultMountOverlay: \(String(format: "%.1f", elapsed))ms")
                self.continueKernelStart(totalStart: totalStart,
                                         sessionId: sessionId,
                                         initCommand: initCommand)
            }
        }
    }

    /// Mount the session's /var/minis tree, then start the shell.
    ///
    /// Split out so the rootfs overlay above can complete off the main thread.
    private func continueKernelStart(totalStart: CFAbsoluteTime,
                                     sessionId: String?,
                                     initCommand: String?) {
        Task { @MainActor in MirrorSpeedTestViewModel.shared.autoDetectOnceIfNeeded() }

        // Mount /var/minis/* for this session BEFORE starting the shell — the
        // shell must see the mounts — but do it ASYNCHRONOUSLY.
        //
        // [T-terminal-mount-watchdog-crash] This used to block the main thread
        // on a DispatchSemaphore until the mount finished. `mountForSession` is
        // isolated to the `ISHExecutionCoordinator` actor and ends up taking
        // iSH's global `pids_lock`, so any guest process holding that lock
        // stalls the wait — and this runs from `.onAppear`, inside a
        // CATransaction commit. Field crash 2026-08-23 20:11: one hung
        // `ssh` left a parent in `do_wait` re-acquiring `pids_lock` every
        // second, `startShell` never got past this line, and the scene-update
        // watchdog killed the app after 10s (0x8BADF00D, 9% CPU — pure block,
        // not a busy loop).
        //
        // Nothing about this needs the main thread to wait. Returning lets the
        // frame commit; the rest of the startup resumes on the main actor once
        // the mount lands. If the kernel is wedged the terminal simply does not
        // open — which is a bad screen, not a terminated app.
        if let sid = sessionId {
            let mountStart = CFAbsoluteTimeGetCurrent()
            logger.info("[StartShell] mountForSession dispatched (async) for \(sid)")
            Task.detached { [weak self] in
                await ISHExecutionCoordinator.shared.mountForSession(sid)
                await MainActor.run {
                    guard let self else { return }
                    self.logger.info("[StartShell] mountForSession: \(String(format: "%.1f", (CFAbsoluteTimeGetCurrent() - mountStart) * 1000))ms")
                    self.finishStartShell(totalStart: totalStart,
                                          sessionId: sessionId,
                                          initCommand: initCommand)
                }
            }
            return
        }

        finishStartShell(totalStart: totalStart, sessionId: sessionId, initCommand: initCommand)
    }

    /// The half of `startShell` that must run AFTER the session mount is in
    /// place: env vars, the login shell itself, and the initial input.
    ///
    /// [T-terminal-mount-watchdog-crash] Split out so the mount can be awaited
    /// instead of blocked on.
    ///
    /// Callers must be on the main thread: both entry points satisfy that —
    /// `startShell` runs from `.onAppear`, and the async path hops through
    /// `MainActor.run` first. Not annotated `@MainActor` because the enclosing
    /// class is not, and annotating just this method would make the
    /// synchronous call from `startShell` illegal.
    private func finishStartShell(totalStart: CFAbsoluteTime,
                                  sessionId: String?,
                                  initCommand: String?) {
        var stepStart = CFAbsoluteTimeGetCurrent()

        // Inject user-defined environment variables
        stepStart = CFAbsoluteTimeGetCurrent()
        let customEnv = EnvVarStore.shared.allAsDict()
        // [T-envvar-disable] Always assign, even when empty. With the old
        // `if !customEnv.isEmpty` guard, deleting or disabling the last
        // variable left the kernel holding the previous environment, so the
        // next terminal still received the variables the user turned off.
        ISHKernel.shared.customEnvironment = customEnv
        logger.info("[StartShell] envVars: \(String(format: "%.1f", (CFAbsoluteTimeGetCurrent() - stepStart) * 1000))ms (\(customEnv.count) vars)")

        // Start shell
        stepStart = CFAbsoluteTimeGetCurrent()
        // Start as login shell (-l) so /etc/profile and /etc/profile.d/*.sh
        // are sourced, enabling command history and line editing.
        let err = ISHKernel.shared.executeCommand(["/bin/sh", "-l"])
        logger.info("[StartShell] executeCommand(/bin/sh -l): \(String(format: "%.1f", (CFAbsoluteTimeGetCurrent() - stepStart) * 1000))ms")
        if err < 0 {
            let msg = "Failed to start shell: \(err)\r\n"
            if let data = msg.data(using: .utf8) {
                emulator.feed(data)
            }
            return
        }

        logger.info("[StartShell] TOTAL: \(String(format: "%.1f", (CFAbsoluteTimeGetCurrent() - totalStart) * 1000))ms (sessionId=\(sessionId ?? "nil"))")

        // If opened from a session, cd to the session's shared directory
        if sessionId != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                if let data = "cd /var/minis && clear\n".data(using: .utf8) {
                    self?.sendInput(data)
                }
                // Pre-fill init command (without newline) so the user can review before pressing Enter
                if let cmd = initCommand, !cmd.isEmpty {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        if let data = cmd.data(using: .utf8) {
                            self?.sendInput(data)
                        }
                    }
                }
            }
        } else if let cmd = initCommand, !cmd.isEmpty {
            // Pre-fill init command (without newline) after shell starts
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                if let data = cmd.data(using: .utf8) {
                    self?.sendInput(data)
                }
            }
        }
    }

    /// Serial queue for sending input to the kernel TTY.
    /// tty_input() acquires a pthread mutex that can block when the kernel is busy,
    /// so we must never call it on the main thread.
    private let inputQueue = DispatchQueue(label: "com.openminis.terminal.input")

    func sendInput(_ data: Data) {
        let tEnq = TerminalRedrawLog.nowMs()
        let size = data.count
        inputQueue.async {
            let tDeq = TerminalRedrawLog.nowMs()
            ISHKernel.shared.sendInput(data)
            let tWrite = TerminalRedrawLog.nowMs()
            TerminalRedrawLog.log(String(format: "sendInput bytes=%d enq->deq=%.1fms write=%.1fms",
                size, tDeq - tEnq, tWrite - tDeq))
        }
    }

    func clearScreen() {
        // Send "clear" command to the shell so it redraws the prompt
        if let data = "clear\n".data(using: .utf8) {
            sendInput(data)
        }
        // Clear scrollback buffer for a completely fresh view
        emulator.activeBuffer.clearScrollback()
    }

    func handleResize(cols: Int, rows: Int) {
        emulator.resize(cols: cols, rows: rows)
        ISHKernel.shared.setTerminalSize(Int32(cols), rows: Int32(rows))
    }
}

// MARK: - Quick Command Button

struct QuickCommandButton: View {
    let label: String
    let icon: String
    var isActive: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: CompatSymbol.resolve(icon))
                    .font(.caption)
                Text(label)
                    .font(.caption)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(isActive ? Color.blue : Color(white: 0.25))
            .foregroundColor(isActive ? .white : .green)
            .cornerRadius(6)
        }
    }
}

#Preview {
    CompatNavigationStack {
        ISHTerminalView()
    }
}
