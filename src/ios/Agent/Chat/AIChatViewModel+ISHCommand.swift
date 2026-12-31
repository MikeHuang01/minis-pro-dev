import Foundation
import Darwin

private let logger = AppLogger(category: "AIChatVM")

// MARK: - Command Execution (ISHShellExecutor)

extension AIChatViewModel {

    // MARK: - Command Execution (ISHShellExecutor)

    /// Result of command execution containing output text and exit code.
    struct CommandResult {
        let output: String
        let exitCode: Int
    }

    /// Execute a command via ISHExecutionCoordinator (serialized, mount-safe).
    /// Returns clean stdout+stderr output without any TTY artifacts, plus the exit code.
    func executeCommand(_ command: String, timeout: TimeInterval? = nil,
                        lineCallback: @escaping (String) -> Void,
                        partialCallback: @escaping (String) -> Void = { _ in }) async throws -> CommandResult {
        let effectiveTimeout = try ValidatedToolTiming.timeoutSeconds(from: timeout, default: defaultCommandTimeout)
        // R19 E3: one `.terminal` lease (quota 1) covers the real shell work:
        // iSH execution, the on-demand bash installer, device/builtin shells
        // and the hybrid device probe. Permission decisions and tool delay
        // happen before executeCommand; bash re-runs happen inside this single
        // lease (no nested acquire), so a waiting command never holds a slot.
        return try await HeavyResourceScheduler.shared.withLease(.terminal) {
            try await self.executeCommandHoldingTerminalLease(command, timeout: effectiveTimeout,
                                                              lineCallback: lineCallback,
                                                              partialCallback: partialCallback)
        }
    }

    private func executeCommandHoldingTerminalLease(_ command: String, timeout: TimeInterval,
                                                   lineCallback: @escaping (String) -> Void,
                                                   partialCallback: @escaping (String) -> Void) async throws -> CommandResult {
        let effectiveTimeout = timeout
        logger.info("Executing command via coordinator (timeout: \(effectiveTimeout)s, bytes: \(command.utf8.count))")

        // [FEAT-minis-fileguard] Device / built-in shell routes do not go
        // through iSH's fakefs, so the kernel hook (the real enforcement) never
        // sees their `rm`/`rmdir`/`mv`. Gate those two routes with the
        // conservative text pre-check instead. The default `.app`/`@linux`
        // route deliberately does NOT pre-check — there the kernel hook is both
        // stronger and free of false positives.
        if let refusal = await fileGuardPrecheckIfNeeded(command) {
            return refusal
        }

        // [T-device-shell] Route by the user's runtime-environment choice BEFORE
        // any iSH-specific work (bashism detection, session guard, ring buffer):
        // a device command must not depend on the iSH kernel being booted, and
        // must not be rewritten into a `bash` launcher that only exists in the
        // guest. `.app` — the default, and the only option without a jailbreak
        // or TrollStore marker — falls straight through to the old path.
        // [T-env-bridge] Explicit side selection in every mode:
        // "@linux <cmd>" always runs in the app's Linux environment (python3,
        // busybox, apk …, with the device visible at /var/minis/device) and
        // "@device <cmd>" always runs in the device shell, never falling back.
        // [T-builtin-shell] `@device` works in every mode, App included: with
        // no reachable device shell it runs in the built-in shell, on the real
        // device filesystem (within what the app's signature allows).
        do {
            let trimmed = command.drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" })
            // Consume the routing token even in App mode; it isn't a Linux executable.
            if trimmed.hasPrefix("@linux ") || trimmed.hasPrefix("@linux\n") {
                let result = try await runAppEnvironmentCommand(String(trimmed.dropFirst(7)), timeout: effectiveTimeout,
                                                                lineCallback: lineCallback,
                                                                partialCallback: partialCallback)
                return Self.tagged(result, side: "linux")
            }
            if AgentRunEnvironment.current == .app,
               trimmed.hasPrefix("@device ") || trimmed.hasPrefix("@device\n") {
                let deviceCommand = String(trimmed.dropFirst(8))
                if BuiltinDeviceShell.isAvailable {
                    return Self.tagged(await runBuiltinShellCommand(deviceCommand, timeout: effectiveTimeout),
                                       side: "device · built-in shell")
                }
                return CommandResult(
                    output: "Error: the built-in device shell is unavailable ("
                        + (BuiltinDeviceShell.loadError ?? "unknown reason") + ").",
                    exitCode: 127)
            }
        }
        if AgentRunEnvironment.current != .app {
            let trimmed = command.drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" })
            if trimmed.hasPrefix("@device ") || trimmed.hasPrefix("@device\n") {
                let deviceCommand = String(trimmed.dropFirst(8))
                if !(DeviceEnvironmentInfo.shared.supportsDeviceShell && DeviceShellExecutor.hasShell),
                   BuiltinDeviceShell.isAvailable {
                    return Self.tagged(await runBuiltinShellCommand(deviceCommand, timeout: effectiveTimeout),
                                       side: "device · built-in shell")
                }
                guard DeviceEnvironmentInfo.shared.supportsDeviceShell, DeviceShellExecutor.hasShell else {
                    return CommandResult(
                        output: "Error: no device shell is reachable"
                            + (DeviceEnvironmentInfo.shared.isSandboxed
                               ? " — this install is still sandboxed (its signature has no no-sandbox entitlement), so /bin/sh and the jailbreak's shell are invisible to it."
                               : " — no sh/bash binary exists on this device (TrollStore without a jailbreak ships none).")
                            + " Use file_read / file_write for device files, or run the command with @linux.",
                        exitCode: 127)
                }
                return Self.tagged(await runDeviceCommand(deviceCommand, timeout: effectiveTimeout,
                                                          lineCallback: lineCallback, partialCallback: partialCallback),
                                   side: "device")
            }
        }

        switch AgentRunEnvironment.current {
        case .app:
            break

        case .device:
            // [T-trollstore-noshell] TrollStore on a stock (non-jailbroken)
            // device has the device file access but no shell binary at all, so
            // every posix_spawn failed with ENOENT. Run the command in the app
            // environment instead and say so; file tools keep using the device.
            // [T-builtin-shell] No /bin/sh on the device: the bundled shell
            // runs the command on the device instead of moving it to Linux.
            if DeviceEnvironmentInfo.shared.supportsDeviceShell, !DeviceShellExecutor.hasShell,
               BuiltinDeviceShell.isAvailable {
                logger.info("[DeviceShell] no shell binary on this device — using the built-in shell")
                return await runBuiltinShellCommand(command, timeout: effectiveTimeout)
            }
            if DeviceEnvironmentInfo.shared.supportsDeviceShell, !DeviceShellExecutor.hasShell {
                logger.warning("[DeviceShell] no shell binary on this device — running in App (iSH) shell")
                let appResult = try await runAppEnvironmentCommand(command, timeout: effectiveTimeout,
                                                                   lineCallback: lineCallback,
                                                                   partialCallback: partialCallback)
                return CommandResult(
                    output: "[fallback: app] this device has no shell (/bin/sh) — TrollStore without a "
                        + "jailbreak ships none — so the command ran in the app's Linux environment. "
                        + "Device files are still reachable with file_read / file_write.\n" + appResult.output,
                    exitCode: appResult.exitCode
                )
            }
            if DeviceEnvironmentInfo.shared.supportsDeviceShell {
                logger.info("Executing command via DEVICE shell (posix_spawn, timeout: \(effectiveTimeout)s, bytes: \(command.utf8.count))")
                return await runDeviceCommand(command, timeout: effectiveTimeout,
                                              lineCallback: lineCallback, partialCallback: partialCallback)
            }
            // Unreachable in practice (`AgentRunEnvironment.current` clamps to
            // `.app` without a marker), but never spawn into a sandbox that can
            // reach nothing: fall through to iSH and say so in the log.
            logger.warning("[DeviceShell] device mode selected without a JB/TrollStore marker — using App (iSH) shell")

        case .hybrid:
            // [T-builtin-shell] Without a device shell, commands the built-in
            // shell knows still run on the device; the rest go to Linux.
            if DeviceEnvironmentInfo.shared.supportsDeviceShell, !DeviceShellExecutor.hasShell,
               BuiltinDeviceShell.knows(command) {
                return Self.tagged(await runBuiltinShellCommand(command, timeout: effectiveTimeout),
                                   side: "device · built-in shell")
            }
            guard DeviceEnvironmentInfo.shared.supportsDeviceShell, DeviceShellExecutor.hasShell else { break }
            if await Self.deviceCommandAvailable(command, timeout: min(effectiveTimeout, 8),
                                                  sessionId: self.sessionId) {
                let deviceResult = await runDeviceCommand(command, timeout: effectiveTimeout,
                                                          lineCallback: lineCallback,
                                                          partialCallback: partialCallback)
                // [T-device-shell] Hybrid only: a command the device shell could
                // not run (not found / not executable / spawn refused) retries in
                // iSH and the output says so. Pure `.device` NEVER falls back —
                // a wrong device path has to stay visible.
                if let reason = Self.deviceFallbackReason(deviceResult) {
                    logger.info("[DeviceShell] hybrid fallback → app: \(reason)")
                    let appResult = try await runAppEnvironmentCommand(command, timeout: effectiveTimeout,
                                                                       lineCallback: lineCallback,
                                                                       partialCallback: partialCallback)
                    return CommandResult(
                        output: "[fallback: app] the device shell could not run this command (\(reason)); "
                            + "it ran in the app environment instead.\n" + appResult.output,
                        exitCode: appResult.exitCode
                    )
                }
                return Self.tagged(deviceResult, side: "device")
            }
            logger.info("[DeviceShell] hybrid: no device binary for this command — ran in app environment")
            let appResult = try await runAppEnvironmentCommand(command, timeout: effectiveTimeout,
                                                               lineCallback: lineCallback,
                                                               partialCallback: partialCallback)
            return CommandResult(
                output: "[fallback: app] this command's binary does not exist on the device; "
                    + "it ran in the app environment instead.\n" + appResult.output,
                exitCode: appResult.exitCode
            )
        }

        return try await runAppEnvironmentCommand(command, timeout: effectiveTimeout,
                                                  lineCallback: lineCallback,
                                                  partialCallback: partialCallback)
    }

    /// [T-route-tag] First line of a device / hybrid command's output: which
    /// side actually ran it. Without it the model (and the user) could only
    /// guess from the output whether @device / @linux had taken effect.
    nonisolated static func tagged(_ result: CommandResult, side: String) -> CommandResult {
        CommandResult(output: "[ran on: \(side)]\n" + result.output, exitCode: result.exitCode)
    }

    // MARK: - [FEAT-minis-fileguard] Device-shell pre-check

    /// True when this command will run in a shell the iSH kernel hook cannot
    /// see (the device shell or the built-in ios_system shell). The default
    /// `.app` / `@linux` route is enforced by fakefs and returns false here.
    private func routesOutsideISHKernel(_ command: String) -> Bool {
        let trimmed = command.drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" })
        if trimmed.hasPrefix("@linux ") || trimmed.hasPrefix("@linux\n") { return false }
        if trimmed.hasPrefix("@device ") || trimmed.hasPrefix("@device\n") { return true }
        switch AgentRunEnvironment.current {
        case .app:
            return false
        case .device:
            return true
        case .hybrid:
            // Hybrid may end in either place; the pre-check is cheap and
            // fail-closed, and the iSH retry still has the kernel hook.
            return true
        }
    }

    /// Scan a device/builtin command and, when it would delete or rename over
    /// something in a protected folder, ask the user exactly as the kernel hook
    /// does. Returns a refusal result (the command never ran), or nil to go on.
    ///
    /// One question per command: the scan collects every protected target and
    /// asks once. A refusal is EPERM-shaped so it reads like the kernel's.
    private func fileGuardPrecheckIfNeeded(_ command: String) async -> CommandResult? {
        guard routesOutsideISHKernel(command) else { return nil }
        let guardInstance = FileDeletionGuard.shared
        let config = guardInstance.currentConfiguration
        guard !config.nothingProtected else { return nil }
        // [R19.6] Device/builtin shells run with HOME=/var/mobile. Targets the
        // pre-check cannot resolve statically (variable, substitution, glob
        // near a protected folder) also need a question here — these routes
        // have no fakefs kernel hook to fall back on.
        let scan = FileGuardShellPrecheck.scan(command: command, config: config, home: "/var/mobile")
        guard scan.needsConfirmation else { return nil }
        let folder = scan.folder ?? ""
        let folderName = scan.folder.map { FileGuardPromptName.forGuestPath($0, config: config) }
            ?? AppLocalized("Protected Folders")
        let targets = scan.protectedTargets + scan.uncertainTargets
        let prompt = FileGuardPrompt(
            id: UUID().uuidString,
            folderName: folderName,
            folderGuestPath: folder,
            samplePaths: targets,
            waitingCount: targets.count,
            othersWaiting: 0,
            operation: scan.operation,
            sessionId: self.sessionId,
            canStopCommand: false,
            canAsk: true,
            uncertain: !scan.uncertainTargets.isEmpty)
        let verdict = await withCheckedContinuation { (continuation: CheckedContinuation<FileGuardVerdict, Never>) in
            Task { @MainActor in
                FileGuardPromptPresenter.shared.present(prompt) { continuation.resume(returning: $0) }
            }
        }
        switch verdict {
        case .allowOnce, .allowForCommand:
            return nil
        case .deny(let why):
            let tally = FileGuardTally()
            tally.record(folder: folder, refusal: why)
            let note = tally.note() ?? "Operation not permitted"
            return CommandResult(
                output: "FileGuard: \(targets.joined(separator: ", ")): Operation not permitted\n\n" + note,
                exitCode: 1)
        }
    }

    /// [T-builtin-shell] One command through the bundled ios_system shell.
    func runBuiltinShellCommand(_ command: String, timeout: TimeInterval) async -> CommandResult {
        let handle = DeviceShellProcessHandle()
        // R19 E4: builtin shell has no child PID, but it is a first-class job:
        // the attached handle lets a per-job stop cancel ios_system in-process.
        let jobId = ShellToolTaskContext.jobId ?? "builtin:\(UUID().uuidString)"
        let key = CommandTaskRegistry.shared.begin(
            jobId: jobId, sessionId: self.sessionId, source: .builtin,
            title: String(command.prefix(120)), timeout: timeout)
        CommandTaskRegistry.shared.attachCancellation(key) { handle.cancel() }
        let result: (output: String, exitCode: Int) = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<(output: String, exitCode: Int), Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: BuiltinDeviceShell.run(command, timeout: timeout, handle: handle))
                }
            }
        } onCancel: {
            handle.cancel()
        }
        let output = Self.clampToolOutput(Self.sanitizeTerminalOutput(result.output))
        CommandTaskRegistry.shared.finish(key,
            state: Task.isCancelled ? .cancelled : .completed, exitCode: result.exitCode)
        syncRunningCommandSlot()
        logger.info("[BuiltinShell] done exit=\(result.exitCode) commandBytes=\(command.utf8.count) outputBytes=\(result.output.utf8.count)")
        return CommandResult(output: output, exitCode: result.exitCode)
    }

    /// [T-device-shell] The original iSH execution path, extracted verbatim so
    /// `executeCommand` can route to it directly and hybrid mode can retry
    /// through it after a device-side failure. Behaviour is unchanged.
    private func runAppEnvironmentCommand(_ command: String, timeout: TimeInterval,
                                          lineCallback: @escaping (String) -> Void,
                                          partialCallback: @escaping (String) -> Void) async throws -> CommandResult {
        let effectiveTimeout = timeout

        // [T-p2-shared-workspace] A helper's shell runs in its parent's bucket.
        guard let sid = fsSessionId else {
            return CommandResult(output: "Error: no session", exitCode: -1)
        }

        // [T-bash-on-demand] Detect busybox-ash-incompatible bash syntax and, if
        // found, transparently install + switch to bash. Install time is NOT
        // charged against `effectiveTimeout` (it has its own budget inside
        // OnDemandBash). Only the shell_execute path reaches here; the
        // interactive terminal uses a different path and is untouched.
        let bashism = BashismDetector.detect(command)
        var bashReminder: String? = nil
        if bashism.needsBash {
            let outcome = await OnDemandBash.shared.ensureBash(executor: ishExecutor(sessionId: sid))
            switch outcome {
            case .available:
                if bashism.mustSwitchInterpreter {
                    // §3.2 M3: run the script via bash by self-writing it in the
                    // guest (base64, single line, no host→fakefs write, self-cleaning).
                    return try await runViaBash(command, sessionId: sid, timeout: effectiveTimeout,
                                                lineCallback: lineCallback, partialCallback: partialCallback)
                }
                // T1 only (script already invokes bash itself) — run as-is under sh.
            case .unavailable(let reason):
                // Fall back to sh; attach a reminder if the command then fails,
                // or immediately for silent-error (S) hits whose failure mode is
                // "looks fine, wrong result" (design §4.2 default-on exception).
                bashReminder = BashismReminder.build(hits: bashism.hits, installFailure: reason)
            }
        }
        return try await runWithReminder(command, sessionId: sid, timeout: effectiveTimeout,
                                         reminder: bashReminder, silentClass: bashism.hasSilent,
                                         lineCallback: lineCallback, partialCallback: partialCallback)
    }

    /// Executor adapter handing OnDemandBash a way to run guest commands.
    private func ishExecutor(sessionId sid: String) -> OnDemandBash.Executor {
        OnDemandBash.Executor(run: { command, timeout in
            // R19 E4: the bash installer probe is a real shell task too. File it
            // under a unique `probe:…` job with its own PID instead of the old
            // empty pidCallback, so the coordinator's stop sweep and the
            // read-only snapshot both see it.
            let probeJobId = ShellToolTaskContext.jobId ?? "probe:\(UUID().uuidString)"
            let key = CommandTaskRegistry.shared.begin(
                jobId: probeJobId, sessionId: self.sessionId, source: .probe,
                title: "bash probe", timeout: timeout)
            let executionId = UUID()
            let r = try? await ISHExecutionCoordinator.shared.execute(
                sessionId: sid, command: command, timeout: timeout,
                ownerId: self.sessionId, jobId: probeJobId, executionId: executionId,
                lineCallback: { _ in }, partialCallback: { _ in },
                pidCallback: { pid in
                    if pid > 0 {
                        var disposition = CommandTaskRegistry.shared.recordSpawn(key, pid: pid)
                        if disposition == .accepted, Task.isCancelled {
                            _ = CommandTaskRegistry.shared.requestStop(jobId: probeJobId)
                            disposition = .killImmediately
                        }
                        if disposition == .killImmediately {
                            ISHExecutionCoordinator.cancelExecution(executionId)
                        }
                    } else {
                        CommandTaskRegistry.shared.clearPID(key)
                    }
                })
            CommandTaskRegistry.shared.finish(key,
                state: r == nil ? .failed : (Task.isCancelled ? .cancelled : .completed),
                exitCode: r?.exitCode)
            return r?.exitCode ?? -1
        })
    }

    /// Sentinel exit code the bash wrapper returns when bash is missing at run
    /// time (distinguishes "bash gone" from a script that legitimately exits
    /// 127). 119 is otherwise unused by our commands.
    private static let bashMissingSentinel = 119

    /// Run `script` under bash by self-writing it in the guest (M3): base64 →
    /// decode to a per-pid temp file → `bash file` → capture rc → delete. No
    /// host→fakefs write, no heredoc, self-cleaning on the same command line.
    /// The wrapper guards on `command -v bash` first so a bash that vanished
    /// between our cache check and now (user `apk del bash`) is detected
    /// precisely (M5) and self-healed inline rather than failing the command.
    private func runViaBash(_ script: String, sessionId sid: String,
                            timeout: TimeInterval,
                            lineCallback: @escaping (String) -> Void,
                            partialCallback: @escaping (String) -> Void = { _ in },
                            allowReinstall: Bool = true) async throws -> CommandResult {
        // [T-heredoc-trailing-newline] Same heredoc-terminator rule applies to
        // the decoded script bash runs: a heredoc that ends the file with no
        // trailing newline fails with "unexpected end of file". Guarantee one.
        let normalized = script.hasSuffix("\n") ? script : script + "\n"
        let b64 = Data(normalized.utf8).base64EncodedString()
        let f = "/tmp/.minis-exec-$$.sh"
        let wrapped = "command -v bash >/dev/null 2>&1 || exit \(Self.bashMissingSentinel); "
            + "printf %s '\(b64)' | base64 -d > \(f) && bash \(f); rc=$?; rm -f \(f); exit $rc"
        let result = try await runRaw(wrapped, sessionId: sid, timeout: timeout,
                                      lineCallback: lineCallback, partialCallback: partialCallback)

        // M5 self-heal: bash disappeared after we cached it available. Re-probe
        // and, once only, try to reinstall + rerun under bash inline so THIS
        // command still succeeds instead of the next one.
        // The coordinator can surface either the raw exit code (119) or the
        // wait(2)-encoded status (119 << 8 = 30464), so accept both.
        if result.exitCode == Self.bashMissingSentinel
            || result.exitCode == (Self.bashMissingSentinel << 8) {
            await OnDemandBash.shared.markDisappeared()
            if allowReinstall {
                let outcome = await OnDemandBash.shared.ensureBash(executor: ishExecutor(sessionId: sid))
                if case .available = outcome {
                    return try await runViaBash(script, sessionId: sid, timeout: timeout,
                                                lineCallback: lineCallback, partialCallback: partialCallback,
                                                allowReinstall: false)
                }
            }
            // Reinstall unavailable → degrade to sh so the script at least runs.
            return try await runRaw(script, sessionId: sid, timeout: timeout,
                                    lineCallback: lineCallback, partialCallback: partialCallback)
        }
        return result
    }

    /// Run `command` and, when a bash reminder applies, append it to the output
    /// per the §4.2 trigger rules (non-zero exit, OR any silent-class hit).
    private func runWithReminder(_ command: String, sessionId sid: String,
                                 timeout: TimeInterval, reminder: String?, silentClass: Bool,
                                 lineCallback: @escaping (String) -> Void,
                                 partialCallback: @escaping (String) -> Void = { _ in }) async throws -> CommandResult {
        let result = try await runRaw(command, sessionId: sid, timeout: timeout,
                                      lineCallback: lineCallback, partialCallback: partialCallback)
        guard let reminder else { return result }
        let shouldAppend = result.exitCode != 0 || silentClass
        guard shouldAppend else { return result }
        return CommandResult(output: result.output + "\n\n" + reminder, exitCode: result.exitCode)
    }

    /// The original coordinator call + output sanitation/truncation, factored
    /// out so the bash/sh/reminder wrappers share one implementation.
    private func runRaw(_ command: String, sessionId sid: String, timeout: TimeInterval,
                        lineCallback: @escaping (String) -> Void,
                        partialCallback: @escaping (String) -> Void = { _ in }) async throws -> CommandResult {
        let effectiveTimeout = timeout
        // R18.1 E4: one `CommandTaskRegistry` entry per shell job, keyed by
        // the tool-use id that `executeSingleToolUse` publishes through
        // `ShellToolTaskContext.jobId` for the duration of the call. A direct
        // `executeCommand` caller outside that scope gets a private id, so it
        // is still tracked and still isolated from every other command.
        // The entry is filed under this VM's own `sessionId` (the issuer),
        // NOT the `sid` workspace key above, which a helper agent shares with
        // its parent: parent and child tasks never share registry entries.
        let commandJobId = ShellToolTaskContext.jobId ?? "shell:\(UUID().uuidString)"
        let taskKey = CommandTaskRegistry.shared.begin(
            jobId: commandJobId, sessionId: self.sessionId, source: .ish,
            title: String(command.prefix(120)), timeout: effectiveTimeout)

        let cmdIdx = await ShellCommandRingBuffer.shared.didStart(command: command, sessionId: sid)

        // [FEAT-minis-fileguard] File this command under its fs_context so a
        // delete the guard intercepts is filed as "this command" — one question
        // per command and folder, not one per file — and so the refusal note
        // can be attached to this command's output. Same token the coordinator
        // stamps the guest task group with (MinisFsRouter.context(for:)).
        let fsContext = MinisFsRouter.shared.context(for: sid)
        FileDeletionGuard.shared.setCommand(commandJobId, forFsContext: fsContext)

        // [T-ios-shellring-counter-leak] Balance didStart on EVERY exit path.
        // The old code called didExit only on the normal-return path below, so a
        // throw (CancellationError / kernelNotBooted) or a cancelled enclosing
        // task leaked `_runningCount` permanently — leaving the entry rendered as
        // "RUNNING" forever in crash reports and making `hasRunningCommand` a
        // one-way latch that pinned keep-alive on for the rest of the process.
        //
        // Deliberately do-catch rather than `defer { Task { … } }`: a detached
        // Task spawned from a defer during CANCELLATION is exactly the case that
        // may never be scheduled, which is the main path we need to cover. An
        // `await` on the error path is structured and always runs. `exitCode`
        // stays nil so the entry records an abort, not a fake exit status.
        let result: ISHCommandResult
        do {
            let executionId = UUID()
            result = try await ISHExecutionCoordinator.shared.execute(
                sessionId: sid,
                command: command,
                timeout: effectiveTimeout,
                // [T-shell-stop-owner] Filed under the shared workspace (`sid`)
                // but owned by THIS session, so its Stop kills only its own.
                ownerId: sessionId,
                // R19 E4: job id lets the single-job stop arm the 3s abandon
                // for exactly this coordinator entry.
                jobId: commandJobId, executionId: executionId,
                // ISHShellExecutor dispatches every line on the main queue
                // already (ISHShellExecutor.m:780/812), so we're guaranteed to
                // run on the main thread here. Calling the MainActor-isolated
                // closure synchronously via `assumeIsolated` avoids spawning a
                // fresh `Task { @MainActor in ... }` per line — that wrapper
                // used to pile up behind high-volume output (one MainActor job
                // per line) and starve other MainActor work such as
                // BrowserUseOffloadBridge's semaphore signal, causing
                // execute_js/navigate to hang inside a Python subprocess.
                lineCallback: { line in
                    MainActor.assumeIsolated { lineCallback(line) }
                },
                partialCallback: { partial in
                    MainActor.assumeIsolated { partialCallback(partial) }
                },
                pidCallback: { [weak self] pid in
                    // R18.1 E4: record the PID under THIS job only, generation
                    // checked. A spawn that lands after the job was already
                    // stop-requested is not adopted; kill exactly that PID.
                    // A non-positive value means the coordinator has dropped
                    // the process (timeout / stop-abandon): drop the PID only.
                    if pid <= 0 {
                        CommandTaskRegistry.shared.clearPID(taskKey)
                        Task { @MainActor in self?.syncRunningCommandSlot() }
                        return
                    }
                    var disposition = CommandTaskRegistry.shared.recordSpawn(taskKey, pid: pid)
                    if disposition == .accepted, Task.isCancelled {
                        // The single-tool stop cancelled this task in the
                        // narrow window between spawn registration and this
                        // callback. Close THIS entry and kill only its PID.
                        _ = CommandTaskRegistry.shared.requestStop(jobId: commandJobId)
                        disposition = .killImmediately
                    }
                    if disposition == .killImmediately {
                        ISHExecutionCoordinator.cancelExecution(executionId)
                    }
                    guard disposition == .accepted else { return }
                    // Unlike lineCallback, pidCallback is invoked from the
                    // coordinator actor context (not the main queue), so we
                    // can't MainActor.assumeIsolated here. It only fires 1-2
                    // times per command so a Task hop is fine.
                    Task { @MainActor in
                        // Project the registry's live tasks for this session
                        // onto the legacy single slot. A finishing sibling
                        // therefore cannot clear a still-running command.
                        self?.syncRunningCommandSlot()
                    }
                }
            )
        } catch {
            // R18.1 E4: close only this job's entry. A late finish from a
            // superseded generation (or a second finish) is ignored by the
            // registry, so it cannot overwrite another run's state.
            let cancelled = Task.isCancelled || (error is CancellationError)
            CommandTaskRegistry.shared.finish(taskKey, state: cancelled ? .cancelled : .failed)
            syncRunningCommandSlot()
            await ShellCommandRingBuffer.shared.didAbort(index: cmdIdx)
            FileDeletionGuard.shared.setCommand(nil, forFsContext: fsContext)
            throw error
        }

        // R19 E4: classify timeout / stopped-abandon precisely so the registry
        // (and the running-tasks panel) shows a reclaimed terminal state.
        switch result.termination {
        case .timedOut:
            CommandTaskRegistry.shared.finish(taskKey, state: .timedOut, exitCode: result.exitCode)
            _ = CommandTaskRegistry.shared.markTimedOut(taskKey)
        case .abandonedAfterStop:
            _ = CommandTaskRegistry.shared.markAbandoned(taskKey)
        case .spawnFailed:
            CommandTaskRegistry.shared.finish(taskKey, state: .failed, exitCode: result.exitCode)
        case .exited:
            CommandTaskRegistry.shared.finish(taskKey,
                state: Task.isCancelled ? .cancelled : .completed, exitCode: result.exitCode)
        }
        syncRunningCommandSlot()
        await ShellCommandRingBuffer.shared.didExit(index: cmdIdx, exitCode: result.exitCode)

        // Fold carriage-return sequences: simulate terminal line-overwrite behaviour.
        // Tools like yt-dlp emit "\r[download] X%" to overwrite the current line; without a TTY
        // every update is captured verbatim, ballooning the output with hundreds of redundant lines.
        // We replay each \r as a real terminal would: later text on the same line overwrites earlier text,
        // so only the final state of each line is kept — matching what you would actually see on screen.
        var output = Self.sanitizeTerminalOutput(result.output)

        // Apply truncation — keep head + tail so the model sees both the beginning and end.
        // [T-device-shell] Shared with the device route (`clampToolOutput`) so both
        // environments truncate identically.
        output = Self.clampToolOutput(output)

        // [FEAT-minis-fileguard] Clear the command registration, then append the
        // refusal note (if a delete was refused) so the model reads the user's
        // decision, not a permission error to work around.
        FileDeletionGuard.shared.setCommand(nil, forFsContext: fsContext)
        if let guardNote = FileDeletionGuard.shared.takeNote(commandId: commandJobId) {
            output = output.isEmpty ? guardNote : output + "\n\n" + guardNote
        }

        return CommandResult(output: output, exitCode: result.exitCode)
    }

    /// Sanitize raw shell output so it matches what a user would actually see on a terminal.
    ///
    /// Two passes are applied in order:
    ///
    /// **Pass 1 — carriage-return folding**
    /// A real TTY processes `\r` by moving the cursor to column 0, causing subsequent
    /// characters to overwrite what was already on that line.  Pipe-captured output has
    /// no TTY, so every `\r`-update is stored verbatim.  Tools like yt-dlp, curl, wget,
    /// and rsync can emit hundreds of progress lines that are pure noise for the model.
    /// We replay the same cursor logic: within each newline-delimited chunk, split on `\r`
    /// and keep only the last non-empty segment — the text a terminal would finally display.
    ///
    /// **Pass 2 — ANSI / VT escape sequence stripping**
    /// After CR-folding the remaining text may still contain ANSI SGR colour/style codes
    /// (e.g. `\033[1;32m`, `\033[0m`), cursor-movement sequences (`\033[A`, `\033[2K`,
    /// `\033[G`), and other CSI/OSC/ST control sequences.  None of these are meaningful
    /// as plain text; stripping them produces clean output the model can reason about.
    static func sanitizeTerminalOutput(_ raw: String) -> String {
        // ── Pass 1: carriage-return folding ──────────────────────────────────────
        let crFolded: String
        if !raw.contains("\r") {
            crFolded = raw
        } else {
            var lines: [String] = []
            for chunk in raw.components(separatedBy: "\n") {
                if !chunk.contains("\r") {
                    lines.append(chunk)
                } else {
                    // Split on \r; the last non-empty segment is what the terminal shows.
                    let segments = chunk.components(separatedBy: "\r")
                    let final = segments.last(where: { !$0.isEmpty }) ?? segments.last ?? ""
                    lines.append(final)
                }
            }
            // Collapse consecutive blank lines left by folding.
            var collapsed: [String] = []
            var blankRun = 0
            for line in lines {
                if line.isEmpty {
                    blankRun += 1
                    if blankRun <= 1 { collapsed.append(line) }
                } else {
                    blankRun = 0
                    collapsed.append(line)
                }
            }
            crFolded = collapsed.joined(separator: "\n")
        }

        // ── Pass 2: ANSI / VT escape sequence stripping ──────────────────────────
        // Covers:
        //   CSI sequences  \033[ … <final byte 0x40-0x7E>  (colours, cursor movement, erase)
        //   OSC sequences  \033] … \007  or  \033] … \033\\  (window title, hyperlinks)
        //   Single-char Fe  \033[A-Z@\[\\\]^_]  (e.g. \033M reverse index)
        //   Literal ESC     \033  (bare, not followed by anything matched above)
        guard crFolded.contains("\u{1B}") else { return crFolded }

        // Single NSRegularExpression is cheap to apply; pattern is anchored to ESC.
        let pattern = "\u{1B}(?:\\[[0-9;]*[A-Za-z@`]|\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)|[@-Z\\\\-_]|\u{1B})"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return crFolded }
        let range = NSRange(crFolded.startIndex..., in: crFolded)
        return regex.stringByReplacingMatches(in: crFolded, range: range, withTemplate: "")
    }

}


// MARK: - [T-device-shell] Device environment detection
//
// One detection pass decides whether this install can run commands against the
// REAL device (a jailbroken or TrollStore-installed build) instead of inside
// the iSH Linux guest. The answer is cached for the process lifetime — none of
// these markers appear or disappear while the app is running.
//
// Four markers, exactly as specified:
//
//   rootful     经典有根越狱：/var/jb 不是符号链接，且 /etc/apt、
//               /Library/MobileSubstrate、/.installed_* 三类中至少两类命中。
//   rootless    无根越狱：/var/jb 是指向 /private/preboot/… 的符号链接。
//   roothide    隐根越狱：根目录存在 .jbroot-<hash> 目录（隐藏的越狱根）。
//   trollstore  巨魔：bundle 同级存在 _TrollStore / _TrollStoreLite 标记，
//               或本进程带 platform-application entitlement（SecTask 查询）。
//
// An App Store build answers "no" to all four. Every probe below is a plain
// stat/readdir/dlopen that a sandboxed app is allowed to perform, so asking the
// question needs neither an entitlement nor a private API — only USING the
// answer does, and that is gated behind the same detection.
enum DeviceJailbreakKind: String, CaseIterable {
    case rootful
    case rootless
    case roothide
    case trollstore

    /// 有根 / 无根 / 隐根 / 巨魔 — the exact words the product spec asks for.
    var displayName: String {
        switch self {
        case .rootful:
            return AppLocalized("有根", comment: "Runtime environment tag: rootful jailbreak")
        case .rootless:
            return AppLocalized("无根", comment: "Runtime environment tag: rootless jailbreak")
        case .roothide:
            return AppLocalized("隐根", comment: "Runtime environment tag: roothide jailbreak")
        case .trollstore:
            return AppLocalized("巨魔", comment: "Runtime environment tag: TrollStore install")
        }
    }
}

extension Notification.Name {
    /// Posted on the main queue once the background device-environment probe
    /// finishes, so views that read `DeviceEnvironmentInfo.current` can refresh.
    static let deviceEnvironmentDidUpdate = Notification.Name("minis.deviceEnvironmentDidUpdate")
}

/// [T-env-tag-refresh] Views read `DeviceEnvironmentInfo.current`, which is the
/// placeholder ("App 环境") until the background probe lands. Nothing observed
/// the completion notification, so the chat-title tag and the Runtime
/// Environment picker stayed on the placeholder even on a jailbroken or
/// TrollStore device. Holding this object re-renders them when it lands.
@MainActor
final class DeviceEnvironmentObserver: ObservableObject {
    static let shared = DeviceEnvironmentObserver()

    @Published private(set) var info: DeviceEnvironmentInfo = DeviceEnvironmentInfo.current
    private var token: NSObjectProtocol?

    private init() {
        token = NotificationCenter.default.addObserver(
            forName: .deviceEnvironmentDidUpdate, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                DeviceEnvironmentObserver.shared.info = DeviceEnvironmentInfo.current
            }
        }
    }
}

/// What this install is running on. `current` never blocks; `shared` resolves
/// synchronously for non-UI callers.
struct DeviceEnvironmentInfo {
    /// Detected kinds, in display order. Empty = plain App (App Store) sandbox.
    let kinds: [DeviceJailbreakKind]
    /// Human-readable evidence, shown in the setting's footer and in the logs.
    let evidence: [String]
    /// `platform-application` entitlement, or nil when SecTask could not be queried.
    let platformApplication: Bool?
    /// The jailbreak root that was resolved (/var/jb, /.jbroot-*, preboot path).
    let jailbreakRoot: String?
    /// [T-sandbox-detect] The app still runs inside the iOS app sandbox: it
    /// cannot list /private/var/mobile. That is the case for any install
    /// whose signature carries no `no-sandbox` entitlement (the plain IPA
    /// installed through TrollStore, or a sideload on a jailbroken device),
    /// whatever jailbreak markers are visible: shell spawns and system paths
    /// are then refused by the sandbox, not by Minis.
    var isSandboxed: Bool = true

    /// Conservative answer used until the background probe lands. Reporting
    /// "App environment" only hides the device-shell options; it never unlocks
    /// anything, so it is always safe to show for a few dozen milliseconds.
    static let placeholder = DeviceEnvironmentInfo(kinds: [],
                                                  evidence: [],
                                                  platformApplication: nil,
                                                  jailbreakRoot: nil)

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cached: DeviceEnvironmentInfo?
    nonisolated(unsafe) private static var probing = false

    /// UI path — **never blocks**.
    ///
    /// [T-ios26-settings-hang] `static let shared = detect()` made the first
    /// reader (a SwiftUI body) block inside `dispatch_once` until the probe
    /// finished. Pre-warming alone did not help: if the settings sheet opened
    /// while the background probe was still running, the main thread waited for
    /// it — which is exactly the 10 s scene-update watchdog (`0x8BADF00D`) seen
    /// on iOS 26/27. `current` returns the cache or the placeholder immediately
    /// and posts `deviceEnvironmentDidUpdate` on the main queue when the real
    /// value lands.
    static var current: DeviceEnvironmentInfo {
        cacheLock.lock()
        if let cached { cacheLock.unlock(); return cached }
        let startProbe = !probing
        if startProbe { probing = true }
        cacheLock.unlock()
        if startProbe {
            DispatchQueue.global(qos: .utility).async {
                let info = detect()
                cacheLock.lock()
                cached = info
                probing = false
                cacheLock.unlock()
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .deviceEnvironmentDidUpdate, object: nil)
                }
            }
        }
        return placeholder
    }

    /// Non-UI path — resolves synchronously. Agent/tool code calls this off the
    /// main thread and wants the real answer on first use.
    static var shared: DeviceEnvironmentInfo {
        cacheLock.lock()
        if let cached { cacheLock.unlock(); return cached }
        cacheLock.unlock()
        let info = detect()
        cacheLock.lock()
        let firstToLand = cached == nil
        if firstToLand { cached = info }
        let value = cached ?? info
        probing = false
        cacheLock.unlock()
        // [T-env-tag-refresh] The synchronous path can be the one that lands
        // the result (agent code reaches it before the UI probe finishes); tell
        // the UI either way, or it keeps showing the placeholder.
        if firstToLand {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .deviceEnvironmentDidUpdate, object: nil)
            }
        }
        return value
    }

    /// Start the one-shot probe at launch, off the main thread.
    static func prewarm() {
        _ = current
    }

    var isJailbroken: Bool { kinds.contains { $0 != .trollstore } }
    var isTrollStore: Bool { kinds.contains(.trollstore) }

    /// The device shell is offered when ANY of the four markers is present:
    /// that is exactly the condition under which posix_spawn can reach the real
    /// filesystem. App Store builds keep the iSH-only behaviour untouched.
    var supportsDeviceShell: Bool { isJailbroken || isTrollStore }

    /// One line for the chat title: "隐根 + 巨魔", or "App 环境" when nothing
    /// was detected. Multiple kinds are joined with " + " so a jailbreak that
    /// also has TrollStore reads as both environments at once.
    var shortLabel: String {
        guard !kinds.isEmpty else {
            return AppLocalized("App 环境", comment: "Runtime environment tag when no jailbreak/TrollStore is detected")
        }
        return kinds.map { $0.displayName }.joined(separator: " + ")
    }

    /// Multi-line summary for Settings › Tools.
    var diagnosticText: String {
        guard !kinds.isEmpty else {
            return AppLocalized("No jailbreak or TrollStore markers were found on this device, so commands run inside the app's own Linux environment.", comment: "Runtime environment footer: App Store build")
        }
        let evidenceText = evidence.isEmpty
            ? AppLocalized("no supporting markers", comment: "Runtime environment footer: empty evidence list")
            : evidence.joined(separator: ", ")
        return AppLocalized("Detected: \(shortLabel). Markers: \(evidenceText).", comment: "Runtime environment footer: detected markers")
    }

    // MARK: Detection

    static func detect() -> DeviceEnvironmentInfo {
        let probeStart = CFAbsoluteTimeGetCurrent()
        defer {
            let ms = (CFAbsoluteTimeGetCurrent() - probeStart) * 1000
            if ms > 40 {
                NSLog("[DeviceShell] detect() took %.0f ms", ms)
            }
        }
        let fm = FileManager.default
        let rootNames = (try? fm.contentsOfDirectory(atPath: "/")) ?? []
        var kinds: [DeviceJailbreakKind] = []
        var evidence: [String] = []
        var jailbreakRoot: String?

        // ── roothide: a hidden .jbroot-<hash> directory ──────────────────────
        // [T-roothide-detect] roothide keeps it next to the app bundles, in
        // /var/containers/Bundle/Application, not at "/" — looking only at the
        // root never found it, so roothide devices showed no jailbreak at all.
        // Both places are checked; the full path is kept as the jailbreak root.
        let bundleAppsDir = "/var/containers/Bundle/Application"
        let jbRootPath: String? = rootNames.first { $0.hasPrefix(".jbroot-") }.map { "/" + $0 }
            ?? ((try? fm.contentsOfDirectory(atPath: bundleAppsDir)) ?? [])
                .first { $0.hasPrefix(".jbroot-") }
                .map { bundleAppsDir + "/" + $0 }

        // ── rootless: /var/jb is a SYMLINK (dopamine / Taurine layout) ───────
        let varJBIsSymlink = isSymlink("/var/jb")

        // ── rootful evidence: at least two of the three classic markers ─────
        // Each class is probed at the real root AND under /var/jb, because a
        // rootless/roothide install keeps the same trees behind its own prefix.
        var evidenceClasses = 0
        if fm.fileExists(atPath: "/etc/apt") || fm.fileExists(atPath: "/var/jb/etc/apt") {
            evidenceClasses += 1
            evidence.append("/etc/apt")
        }
        if fm.fileExists(atPath: "/Library/MobileSubstrate")
            || fm.fileExists(atPath: "/var/jb/Library/MobileSubstrate") {
            evidenceClasses += 1
            evidence.append("/Library/MobileSubstrate")
        }
        if let marker = rootNames.first(where: { $0.hasPrefix(".installed_") }) {
            evidenceClasses += 1
            evidence.append("/" + marker)
        }

        if let jbRootPath {
            // roothide owns the root marker; a /var/jb symlink pointing into
            // .jbroot-* is the same install, not a separate rootless one.
            kinds.append(.roothide)
            jailbreakRoot = jbRootPath
            evidence.append(jbRootPath)
        } else if varJBIsSymlink {
            kinds.append(.rootless)
            let resolved = resolvedPath("/var/jb") ?? "/var/jb"
            jailbreakRoot = resolved
            evidence.append("/var/jb → \(resolved)")
        } else if evidenceClasses >= 2 {
            kinds.append(.rootful)
            if fm.fileExists(atPath: "/var/jb") { jailbreakRoot = "/var/jb" }
        }

        // ── trollstore: marker next to the .app, or a platform binary ───────
        // [T-sectask-uaf-crash] Query the entitlement only when the cheap
        // file-system marker did not already answer. That keeps the SecTask
        // lookup — the call that used to fault inside Security — off the path
        // for every install that does carry a marker.
        var platformApp: Bool?
        if let marker = trollStoreMarker() {
            kinds.append(.trollstore)
            evidence.append(marker)
        } else if kinds.isEmpty {
            platformApp = hasPlatformApplicationEntitlement()
            // platform-application alone already means "not a sandboxed App
            // Store build": only TrollStore/JB signing grants it, so on its own
            // it is TrollStore evidence. When a jailbreak marker already fired
            // we keep the jailbreak label and do not claim TrollStore.
            if platformApp == true {
                kinds.append(.trollstore)
                evidence.append("platform-application entitlement")
            }
        }

        let info = DeviceEnvironmentInfo(kinds: kinds, evidence: evidence,
                                         platformApplication: platformApp,
                                         jailbreakRoot: jailbreakRoot,
                                         isSandboxed: probeSandboxed())
        if !kinds.isEmpty {
            NSLog("[DeviceShell] environment=\(info.shortLabel) evidence=\(evidence.joined(separator: ","))")
        }
        return info
    }

    // MARK: Probes

    /// [T-sandbox-detect] A sandboxed app may list "/", /usr/lib and /etc,
    /// but never the mobile user's home or the bundle container root.
    static func probeSandboxed() -> Bool {
        for dir in ["/private/var/mobile/Library", "/private/var/containers/Bundle/Application"] {
            if let handle = opendir(dir) {
                closedir(handle)
                return false
            }
        }
        return true
    }

    /// lstat-based symlink test: `attributesOfItem` is not guaranteed to keep
    /// the link itself, lstat always does.
    private static func isSymlink(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK)
    }

    /// Fully resolved path (all symlinks followed), or nil when it does not exist.
    static func resolvedPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// TrollStore drops a `_TrollStore` (or `_TrollStoreLite`) directory next to
    /// the .app inside the bundle container. Some repacks put it inside the
    /// bundle instead, so both levels are checked.
    private static func trollStoreMarker() -> String? {
        let fm = FileManager.default
        let bundlePath = Bundle.main.bundlePath
        let containerPath = (bundlePath as NSString).deletingLastPathComponent
        let names = ["_TrollStore", "_TrollStoreLite"]
        for name in names {
            let beside = (containerPath as NSString).appendingPathComponent(name)
            if fm.fileExists(atPath: beside) { return beside }
        }
        for name in names {
            let inside = (bundlePath as NSString).appendingPathComponent(name)
            if fm.fileExists(atPath: inside) { return inside }
        }
        return nil
    }

    /// `platform-application`, answered by `csops` first and only then by SecTask.
    ///
    /// [T-sectask-uaf-crash] `csops(pid, CS_OPS_STATUS, …)` answers the same
    /// question a `platform-application` entitlement does: CS_PLATFORM_BINARY is
    /// exactly the flag such a signature sets. It is a plain syscall — no
    /// `SecTaskRef`, no `CFString` handed to Security — which matters because
    /// the SecTask route is what faulted on iOS 15/16 (see
    /// `platformApplicationViaSecTask`). SecTask stays only as a fallback for
    /// the case where the private symbol cannot be resolved.
    static func hasPlatformApplicationEntitlement() -> Bool? {
        if let viaCsops = isPlatformBinaryViaCsops() { return viaCsops }
        return platformApplicationViaSecTask()
    }

    /// CS_OPS_STATUS = 0, CS_PLATFORM_BINARY = 0x0400_0000.
    /// Returns nil when the private symbol or the syscall is unavailable, so the
    /// caller can fall back instead of reporting a false negative.
    private static func isPlatformBinaryViaCsops() -> Bool? {
        // RTLD_DEFAULT is `(void *)-2`; spelled out so the Optional never has
        // to be implicitly unwrapped inside dlsym's IUO parameter.
        guard let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2),
              let sym = dlsym(defaultHandle, "csops") else { return nil }
        typealias CsopsFn = @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer?, Int) -> Int32
        let csops = unsafeBitCast(sym, to: CsopsFn.self)
        var flags: UInt32 = 0
        let rc = withUnsafeMutablePointer(to: &flags) { ptr -> Int32 in
            csops(getpid(), 0, UnsafeMutableRawPointer(ptr), MemoryLayout<UInt32>.size)
        }
        guard rc == 0 else { return nil }
        return (flags & 0x0400_0000) != 0
    }

    /// `platform-application` via SecTask, resolved with dlsym so the build does
    /// not need Security.framework as a hard link dependency (and so the App
    /// Store variant simply gets nil if the symbols are stripped).
    ///
    /// [T-sectask-uaf-crash] Two rules here, both learned from a SIGSEGV inside
    /// Security on iOS 15/16 — the crash happened the first time Settings read
    /// `DeviceEnvironmentInfo.shared`, i.e. on first access to this function:
    ///
    /// 1. The `CFString` key has to outlive the call. `"x" as CFString` bridges
    ///    to a temporary whose only owner was the expression, so the raw pointer
    ///    handed to `SecTaskCopyValueForEntitlement` could already be dangling
    ///    (fault address was garbage, SEGV_ACCERR). `withExtendedLifetime` pins
    ///    it for the duration of the call.
    /// 2. Never `dlclose`. The old fallback handle was the main executable's
    ///    (`dlopen(nil)`), and closing that is undefined behaviour; even closing
    ///    a framework handle can pull symbols out from under later callers.
    ///    Security lives in the dyld shared cache, so leaving it open costs
    ///    nothing.
    private static func platformApplicationViaSecTask() -> Bool? {
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY) else {
            return nil
        }
        guard let createSym = dlsym(handle, "SecTaskCreateFromSelf"),
              let copySym = dlsym(handle, "SecTaskCopyValueForEntitlement") else { return nil }

        typealias CreateTaskFn = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
        typealias CopyEntitlementFn = @convention(c) (UnsafeMutableRawPointer?,
                                                      UnsafeRawPointer?,
                                                      UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
        let createTask = unsafeBitCast(createSym, to: CreateTaskFn.self)
        let copyEntitlement = unsafeBitCast(copySym, to: CopyEntitlementFn.self)

        guard let task = createTask(nil) else { return nil }
        let keyString = "platform-application" as CFString
        let value = withExtendedLifetime(keyString) {
            copyEntitlement(task, UnsafeRawPointer(Unmanaged.passUnretained(keyString).toOpaque()), nil)
        }
        guard let value else { return nil }
        let object = Unmanaged<AnyObject>.fromOpaque(value).takeRetainedValue()
        if let number = object as? NSNumber { return number.boolValue }
        if let flag = object as? Bool { return flag }
        return nil
    }
}

// MARK: - [T-device-shell] posix_spawn executor

/// Cancellation/stop handle for one device-shell child. The child is spawned as
/// the leader of its own process group, so every kill targets `-pid` and takes
/// the whole tree down with it.
final class DeviceShellProcessHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t = 0
    private var cancelled = false

    /// Returns true when the handle was already cancelled, so the caller can
    /// kill a child that was spawned after the stop request.
    func attach(_ newPid: pid_t) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pid = newPid
        return cancelled
    }

    /// The child pid, 0 before spawn. Read by `runDeviceCommand` to clear the
    /// published pid only when it is still ours.
    var currentPid: pid_t {
        lock.lock()
        defer { lock.unlock() }
        return pid
    }

    /// [T-builtin-shell] Polled by the in-process built-in shell, which has no
    /// child pid to signal.
    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    // Only the worker owning waitpid can signal the child. A delayed PID-only
    // callback could target another process after waitpid releases this PID.
    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

/// Carries the model-facing callbacks into the background execution queue.
/// The callbacks themselves are not Sendable; the box is, and it calls them on
/// the single reader thread — the same happens-before guarantee the iSH path
/// gets from the coordinator (no callback outlives `run`).
final class DeviceShellCallbackBox: @unchecked Sendable {
    private let onLine: (String) -> Void
    private let onPartial: (String) -> Void
    /// Called once with the child pid, from the reader thread. Used to publish
    /// `runningCommandPid` so the app's background keep-alive covers a device
    /// command exactly like it covers an iSH one.
    private let onSpawn: (pid_t) -> Void

    init(onLine: @escaping (String) -> Void,
         onPartial: @escaping (String) -> Void,
         onSpawn: @escaping (pid_t) -> Void = { _ in }) {
        self.onLine = onLine
        self.onPartial = onPartial
        self.onSpawn = onSpawn
    }

    func line(_ text: String) { onLine(text) }
    func partial(_ text: String) { onPartial(text) }
    func spawned(_ pid: pid_t) { onSpawn(pid) }
}

/// Runs one command in the REAL iOS environment: no iSH guest, no fakefs.
///
/// Mirrors what the iSH path gives the model — stdout+stderr captured together,
/// a hard timeout, and a process-group kill so a shell that spawns children
/// cannot outlive it — because the two routes are interchangeable from the
/// tool's point of view.
// MARK: - [T-trollstore-root] Root execution (persona spawn)

/// Runs device-shell children as root on a TrollStore / jailbreak install.
///
/// TrollStore's own root helper uses the same mechanism: the private
/// `posix_spawnattr_set_persona_*_np` SPI with persona uid/gid 0, which the
/// kernel honours only for a process signed with `com.apple.private.persona-mgmt`
/// (see Minis-TrollStore.entitlements). The SPI is resolved with dlsym, so a
/// build or OS without it simply reports root as unavailable.
enum DeviceRootExecution {
    /// User switch (Agent Tools › Linux Acceleration › Device Capabilities). Default on:
    /// the switch only matters once the probe has shown root is really there.
    static let enabledKey = "agent.device.runAsRoot"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    /// Root is used for a spawn only when the user allows it AND the probe saw
    /// a root child. Probes on first use, so call it off the main thread (the
    /// device-shell executor already runs there).
    static var shouldSpawnAsRoot: Bool {
        guard isEnabled else { return false }
        if let known = availability { return known }
        return probe()
    }

    private typealias PersonaFn = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, uid_t, UInt32) -> Int32
    private typealias PersonaIdFn = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, uid_t) -> Int32

    /// POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE, and the persona id TrollStore uses.
    private static let personaOverride: UInt32 = 1
    private static let personaId: uid_t = 99

    private static func symbol(_ name: String) -> UnsafeMutableRawPointer? {
        guard let handle = UnsafeMutableRawPointer(bitPattern: -2) else { return nil }
        return dlsym(handle, name)
    }

    /// Put the persona attributes on `attr`. False when the SPI is missing.
    @discardableResult
    static func applyRootPersona(_ attr: inout posix_spawnattr_t?) -> Bool {
        guard let setPersona = symbol("posix_spawnattr_set_persona_np"),
              let setUid = symbol("posix_spawnattr_set_persona_uid_np"),
              let setGid = symbol("posix_spawnattr_set_persona_gid_np") else { return false }
        let persona = unsafeBitCast(setPersona, to: PersonaFn.self)
        let uid = unsafeBitCast(setUid, to: PersonaIdFn.self)
        let gid = unsafeBitCast(setGid, to: PersonaIdFn.self)
        return withUnsafeMutablePointer(to: &attr) { ptr in
            persona(ptr, personaId, personaOverride) == 0
                && uid(ptr, 0) == 0
                && gid(ptr, 0) == 0
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cachedAvailability: Bool?

    /// Last probe result, nil before the first probe finished.
    static var availability: Bool? {
        lock.lock(); defer { lock.unlock() }
        return cachedAvailability
    }

    /// Spawn this executable as root with `--minis-root-probe`; the image
    /// constructor in ISHKernel.m exits 0 only when it really runs as uid 0.
    /// Blocking (up to ~5 s) — call off the main thread.
    @discardableResult
    static func probe() -> Bool {
        let result = runProbe()
        lock.lock(); cachedAvailability = result; lock.unlock()
        NSLog("[DeviceShell] root execution %@", result ? "available" : "unavailable")
        return result
    }

    private static func runProbe() -> Bool {
        guard DeviceEnvironmentInfo.shared.supportsDeviceShell,
              let exe = Bundle.main.executablePath else { return false }
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        guard applyRootPersona(&attr) else { return false }

        let argvStrings: [String] = [exe, "--minis-root-probe"]
        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        argv.append(nil)
        defer { for pointer in argv { free(pointer) } }

        var pid = pid_t(0)
        let rc: Int32 = argv.withUnsafeMutableBufferPointer { argvBuf in
            posix_spawn(&pid, exe, nil, &attr, argvBuf.baseAddress, nil)
        }
        guard rc == 0, pid > 0 else {
            NSLog("[DeviceShell] root probe spawn failed: %@", String(cString: strerror(rc)))
            return false
        }

        let deadline = Date().addingTimeInterval(5)
        var status: Int32 = 0
        while true {
            let done = waitpid(pid, &status, WNOHANG)
            if done == pid { break }
            if done < 0 && errno != EINTR { return false }
            if Date() >= deadline {
                kill(pid, SIGKILL)
                _ = waitpid(pid, &status, 0)
                return false
            }
            usleep(20_000)
        }
        // WIFEXITED / WEXITSTATUS are macros Swift does not import.
        let exited = (status & 0x7f) == 0
        let exitCode = (status >> 8) & 0xff
        return exited && exitCode == 0
    }
}

enum DeviceShellExecutor {

    /// [T-jb-roots] Jailbreak prefixes, most specific first. rootless keeps its
    /// tree behind /var/jb; roothide has NO /var/jb and uses a hidden
    /// /.jbroot-<hash> instead, which only `DeviceEnvironmentInfo` knows — a
    /// hard-coded /var/jb found no shell and no tools there at all.
    static var jailbreakPrefixes: [String] {
        var prefixes: [String] = []
        if let root = DeviceEnvironmentInfo.shared.jailbreakRoot, root != "/" {
            prefixes.append(root)
        }
        if !prefixes.contains("/var/jb") { prefixes.append("/var/jb") }
        return prefixes
    }

    /// Jailbreak prefixes first so their usr/bin tools win over the handful of
    /// binaries iOS keeps in /usr/bin and /bin.
    static var pathValue: String {
        let jb = jailbreakPrefixes.flatMap { root in
            ["usr/bin", "bin", "usr/sbin", "sbin", "usr/local/bin"].map { root + "/" + $0 }
        }
        return (jb + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]).joined(separator: ":")
    }

    /// First existing shell wins. Stock iOS (TrollStore without a jailbreak)
    /// ships NO shell, so `hasShell` can be false — see `runDeviceCommand`.
    static var shellCandidates: [String] {
        let jb = jailbreakPrefixes.flatMap { root in
            ["usr/bin/sh", "bin/sh", "usr/bin/bash", "bin/bash", "usr/bin/zsh"].map { root + "/" + $0 }
        }
        return jb + ["/bin/sh", "/usr/bin/sh", "/bin/bash", "/usr/bin/bash"]
    }

    /// [T-trollstore-noshell] True when any shell binary exists on the device.
    static var hasShell: Bool {
        let fm = FileManager.default
        return shellCandidates.contains { fm.isExecutableFile(atPath: $0) }
    }

    /// Shell builtins — a hybrid-mode probe must not look for these on PATH.
    static let shellBuiltins: Set<String> = [
        "cd", "echo", "printf", "export", "unset", "set", "shift", "eval", "exec",
        "source", ".", ":", "true", "false", "test", "[", "local", "return", "trap",
        "umask", "wait", "read", "pwd", "type", "command", "alias", "unalias",
        "times", "ulimit", "break", "continue", "exit", "getopts", "hash", "kill",
        "sleep", "if", "for", "while", "case", "function", "then", "else", "fi",
    ]

    /// Grace period between SIGTERM and SIGKILL.
    static let killGrace: TimeInterval = 2.0

    struct Result {
        let output: String
        let exitCode: Int
        let timedOut: Bool
    }

    static var shellPath: String {
        let fm = FileManager.default
        for candidate in shellCandidates where fm.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return "/bin/sh"
    }

    /// Where the child starts. An app's default cwd is "/", which is read-only
    /// on iOS — a plain `mkdir out` would fail with EROFS. Prefer the real home
    /// (a platform binary can write it), else the app container, else tmp.
    static var workingDirectory: String {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        let candidates = ["/var/mobile", NSHomeDirectory(), NSTemporaryDirectory()]
        for candidate in candidates {
            guard fm.fileExists(atPath: candidate, isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  fm.isWritableFile(atPath: candidate) else { continue }
            return candidate
        }
        return NSHomeDirectory()
    }

    // MARK: Environment

    /// A deliberately small, explicit environment: jailbroken tools need PATH
    /// and HOME, and inheriting the app's own environment would leak sandbox
    /// paths (container UUIDs) into every command output.
    static func deviceEnvironment(rootPersonaApplied: Bool = false) -> [String] {
        var env = [
            "PATH=\(pathValue)",
            "HOME=/var/mobile",
            "TMPDIR=/tmp",
            // [T-minisdev-device-user] v2's tool proxy needs to know whether
            // minis-device starts as root so it can drop to mobile only when
            // necessary. With the user's root-command switch off, invoking
            // `sudo -u mobile` is both unnecessary and may fail.
            "MINIS_DEVICE_UID=\(rootPersonaApplied ? 0 : geteuid())",
            "LANG=en_US.UTF-8",
            "LC_ALL=en_US.UTF-8",
            "TERM=dumb",
            "SHELL=\(shellPath)",
            "PWD=\(workingDirectory)",
        ]
        // [T-env-bridge] Where the Linux environment lives on the device, so a
        // device command can hand files to Linux and pick results up again:
        // $LINUX_ROOT/<path> is the Linux file /<path>, $MINIS_DIR is /var/minis.
        let linuxRoot = RootfsManager.shared.dataPath.path
        env.append("LINUX_ROOT=\(linuxRoot)")
        env.append("MINIS_DIR=\(linuxRoot)/var/minis")
        if let root = DeviceEnvironmentInfo.shared.jailbreakRoot {
            env.append("JB_ROOT=\(root)")
            env.append("JBROOT=\(root)")
        }
        return env
    }

    // MARK: Execution

    static func run(_ command: String, timeout: TimeInterval,
                    handle: DeviceShellProcessHandle,
                    onLine: (String) -> Void,
                    onPartial: (String) -> Void,
                    onSpawn: (pid_t) -> Void = { _ in },
                     useRootPersona: Bool? = nil) -> Result {
        guard !handle.isCancelled else {
            return Result(output: "[device-shell] Cancelled before launch", exitCode: 130, timedOut: false)
        }
        let startedAt = ProcessInfo.processInfo.systemUptime
        let shell = shellPath
        var pipeFDs: [Int32] = [0, 0]
        guard pipe(&pipeFDs) == 0 else {
            return Result(output: "Error: device shell pipe() failed (errno \(errno))",
                          exitCode: -1, timedOut: false)
        }
        let readFD = pipeFDs[0]
        let writeFD = pipeFDs[1]

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        posix_spawn_file_actions_adddup2(&fileActions, writeFD, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, writeFD, STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, readFD)
        posix_spawn_file_actions_addclose(&fileActions, writeFD)

        // Own process group: pgid == child pid, so kill(-pid) reaches the whole
        // tree (`sh -c "sleep 100 & wait"` included).
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)
        // [T-trollstore-root] uid 0 when the probe confirmed it and the user
        // left "Run Device Commands as Root" on.
        let wantsRootPersona = useRootPersona ?? DeviceRootExecution.shouldSpawnAsRoot
        let rootPersonaApplied = wantsRootPersona && DeviceRootExecution.applyRootPersona(&attr)

        defer {
            posix_spawn_file_actions_destroy(&fileActions)
            posix_spawnattr_destroy(&attr)
        }

        // Start in a writable directory: the app's default cwd is "/", which is
        // read-only on iOS, so a relative `mkdir out` would fail with EROFS.
        // Expressed in the script instead of via
        // posix_spawn_file_actions_addchdir_np so no extra SDK surface is used.
        let script = "cd " + shellQuote(workingDirectory) + " 2>/dev/null || true; " + command
        // Explicit element type on the literal: with the result annotated as
        // [UnsafeMutablePointer<CChar>?], the type checker pushes that element
        // type back into the literal and then rejects the Strings. (It compiled
        // nowhere until this build — the payload only ever reached CI through
        // this patch.)
        let argvStrings: [String] = [shell, "-c", script]
        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        argv.append(nil)
        let envStrings: [String] = deviceEnvironment(rootPersonaApplied: rootPersonaApplied)
        var envp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        envp.append(nil)

        var pid = pid_t(0)
        let spawnResult: Int32 = argv.withUnsafeMutableBufferPointer { argvBuf in
            envp.withUnsafeMutableBufferPointer { envBuf in
                posix_spawn(&pid, shell, &fileActions, &attr,
                            argvBuf.baseAddress, envBuf.baseAddress)
            }
        }
        for pointer in argv { free(pointer) }
        for pointer in envp { free(pointer) }

        guard spawnResult == 0 else {
            _ = close(readFD)
            _ = close(writeFD)
            return Result(output: "Error: posix_spawn(\(shell)) failed: \(String(cString: strerror(spawnResult))) (errno \(spawnResult))",
                          exitCode: -1, timedOut: false)
        }

        // Parent no longer writes.
        _ = close(writeFD)
        _ = handle.attach(pid)
        onSpawn(pid)
        var status: Int32 = 0
        var exitAt: TimeInterval?
        var eof = false
        var failure: String?
        var drainClipped = false
        var raw = Data()
        var pendingLine: [UInt8] = []
        var buf = [UInt8](repeating: 0, count: 8192)
        var timedOut = false
        var outputClipped = false
        let maxBytes = 16 * 1024 * 1024

        while true {
            let now = ProcessInfo.processInfo.systemUptime
            let elapsed = now - startedAt
            if exitAt == nil {
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid {
                    exitAt = now
                } else if waited < 0 {
                    if errno == EINTR { continue }
                    failure = "waitpid failed (errno \(errno))"
                    break // Ownership unknown: never send another signal.
                }
            }
            if let exitAt {
                if eof { break }
                if now - exitAt >= 1.5 { drainClipped = true; break }
            } else if handle.isCancelled || failure != nil || elapsed >= timeout {
                timedOut = !handle.isCancelled && failure == nil
                // Transfer ownership exactly once. Do not keep the tool result
                // waiting for the grace interval or an uninterruptible child.
                Self.reapLater(pid, phase: .terminate)
                break
            }
            if eof { usleep(20_000); continue }

            let waitMs = Int32(max(1.0, min(100.0, (exitAt.map { $0 + 1.5 - now } ?? (timeout - elapsed)) * 1000)))
            var descriptor = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            let polled = poll(&descriptor, 1, waitMs)
            if polled < 0 {
                if errno == EINTR { continue }
                failure = "poll failed (errno \(errno))"
                eof = true
                continue
            }
            if polled == 0 { continue }

            let readCount = read(readFD, &buf, buf.count)
            if readCount > 0 {
                let chunk = Data(bytes: buf, count: readCount)
                guard raw.count < maxBytes else {
                    outputClipped = true
                    continue
                }
                let room = maxBytes - raw.count
                raw.append(contentsOf: chunk.prefix(room))
                if readCount > room { outputClipped = true }

                // Stream complete lines as they arrive (live tool output).
                let bytes = [UInt8](chunk)
                var lineStart = 0
                for index in 0..<bytes.count where bytes[index] == 0x0A {
                    pendingLine.append(contentsOf: bytes[lineStart..<index])
                    onLine(String(decoding: pendingLine, as: UTF8.self))
                    pendingLine.removeAll(keepingCapacity: true)
                    lineStart = index + 1
                }
                if lineStart < bytes.count {
                    pendingLine.append(contentsOf: bytes[lineStart..<bytes.count])
                }
                // `\r` progress segments (yt-dlp/curl style) feed the live badge.
                if chunk.contains(0x0D),
                   let tail = String(decoding: chunk, as: UTF8.self)
                    .split(separator: "\r", omittingEmptySubsequences: true).last,
                   !tail.isEmpty {
                    onPartial(String(tail))
                }
            } else if readCount == 0 {
                eof = true
            } else if errno != EINTR && errno != EAGAIN {
                failure = "read failed (errno \(errno))"
                eof = true
            }
        }

        if !pendingLine.isEmpty {
            onLine(String(decoding: pendingLine, as: UTF8.self))
        }

        _ = close(readFD)

        // POSIX wait-status decoding. WIFEXITED()/WEXITSTATUS() are C macros and
        // are not visible to Swift: low 7 bits carry the signal, bits 8-15 the
        // exit code.
        let signalBits = status & 0x7f
        let exitCode: Int
        if timedOut {
            exitCode = 124
        } else if failure != nil {
            exitCode = 125 // Already spawned: do not retry as a launch failure.
        } else if handle.isCancelled {
            exitCode = 130
        } else if signalBits == 0 {
            exitCode = Int((status >> 8) & 0xff)
        } else if signalBits != 0x7f {
            exitCode = 128 + Int(signalBits)
        } else {
            exitCode = -1
        }

        var output = String(decoding: raw, as: UTF8.self)
        if let failure { output += "\n[device-shell] \(failure); output may be incomplete." }
        if drainClipped { output += "\n[device-shell] Post-exit drain expired; output truncated." }
        if outputClipped {
            output += "\n\n[device-shell] Output exceeded \(maxBytes / (1024 * 1024)) MB — later output was dropped."
        }
        return Result(output: output, exitCode: exitCode, timedOut: timedOut)
    }

    // Exclusive handoff from the consumer. Never block a worker or signal a
    // process once ownership is lost, even on a kernel wait error.
    private static let reapQueue = DispatchQueue(label: "com.minis.device.reap", qos: .utility)
    private enum ReapPhase: Sendable { case terminate, escalate, wait }
    private static func reapLater(_ child: pid_t, phase: ReapPhase, delay: TimeInterval = 0) {
        reapQueue.asyncAfter(deadline: .now() + delay) {
            var status: Int32 = 0
            let result = waitpid(child, &status, WNOHANG)
            if result < 0 && errno == EINTR {
                reapLater(child, phase: phase, delay: 0.01)
                return
            }
            guard result == 0 else { return }
            switch phase {
            case .terminate:
                _ = kill(-child, SIGTERM)
                reapLater(child, phase: .escalate, delay: killGrace)
            case .escalate:
                _ = kill(-child, SIGKILL)
                reapLater(child, phase: .wait, delay: 0.05)
            case .wait:
                reapLater(child, phase: .wait, delay: 0.5)
            }
        }
    }

    // MARK: Hybrid probe helpers

    /// Single-quote for `sh -c` (POSIX safe: ' → '\'').
    static func shellQuote(_ value: String) -> String {
        guard !value.isEmpty else { return "''" }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The first word that will actually be looked up on PATH, skipping
    /// `FOO=bar` assignments and `sudo`/`env`-style wrappers. Returns nil when
    /// the command line is not statically probeable (`$VAR`, globs, `#comment`,
    /// operators first) — hybrid mode then keeps using iSH rather than guessing.
    static func isAssignmentToken(_ token: String) -> Bool {
        token.range(of: "^[A-Za-z_][A-Za-z0-9_]*=", options: .regularExpression) != nil
    }

    static func firstExecutableWord(_ command: String) -> String? {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        scan: for character in command {
            if let activeQuote = quote {
                if character == activeQuote { quote = nil } else { current.append(character) }
                continue
            }
            switch character {
            case "'", "\"":
                quote = character
            case " ", "\t", "\r":
                if !current.isEmpty { tokens.append(current); current = "" }
            case "\n", ";", "|", "&":
                if !current.isEmpty { tokens.append(current); current = "" }
                // [T-hybrid-routing] `P="/path"; ls "$P"` — a statement made
                // only of assignments has no command of its own; the real
                // first command is in the next statement. Ending the scan
                // here returned nil and sent the whole line to Linux.
                if !tokens.isEmpty, tokens.allSatisfy(Self.isAssignmentToken) {
                    tokens.removeAll()
                    continue
                }
                break scan
            case "\\":
                continue
            default:
                current.append(character)
            }
            if tokens.count > 8 { break scan }
        }
        if !current.isEmpty { tokens.append(current) }

        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            let isAssignment = token.contains("=")
                && !token.hasPrefix("=")
                && !token.hasPrefix("/")
                && token.range(of: "^[A-Za-z_][A-Za-z0-9_]*=", options: .regularExpression) != nil
            if isAssignment { index += 1; continue }
            if ["sudo", "env", "nohup", "nice", "time", "command", "exec"].contains(token) {
                index += 1
                continue
            }
            break
        }
        guard index < tokens.count else { return nil }
        let word = tokens[index]
        guard !word.isEmpty, word != "#", !word.hasPrefix("-") else { return nil }
        // Dynamic or glob-expanded words cannot be answered by `command -v`
        // on a path that has not been expanded the same way.
        if word.contains("$") || word.contains("`") || word.contains("*")
            || word.contains("?") || word.contains("(") {
            return nil
        }
        return word
    }
}

// MARK: - [T-device-shell] Routing (device / hybrid)

extension AIChatViewModel {

    /// Run one command through the device executor and shape the result exactly
    /// like the iSH path does (CR folding + ANSI stripping + head/tail clamp),
    /// so the model cannot tell the two environments apart by output format.
    func runDeviceCommand(_ command: String, timeout: TimeInterval,
                          lineCallback: @escaping (String) -> Void,
                          partialCallback: @escaping (String) -> Void) async -> CommandResult {
        let started = Date()
        // R19 E4: the `.device` posix_spawn shell is now a per-job registry
        // entry (it used to write only the legacy single slot, and its onSpawn
        // callback was never forwarded, leaving the slot at 0).
        let jobId = ShellToolTaskContext.jobId ?? "device:\(UUID().uuidString)"
        let key = CommandTaskRegistry.shared.begin(
            jobId: jobId, sessionId: self.sessionId, source: .device,
            title: String(command.prefix(120)), timeout: timeout)
        let handle = DeviceShellProcessHandle()
        // Registry stop invokes this outside its lock; DeviceShellProcessHandle
        // sends host SIGTERM (then SIGKILL) to the child's own process group.
        CommandTaskRegistry.shared.attachCancellation(key) { handle.cancel() }
        // Publish the child pid so the background keep-alive treats a device
        // command like an iSH one (the single-slot `runningCommandPid` is the
        // shape the rest of the app already expects).
        let box = DeviceShellCallbackBox(
            onLine: lineCallback,
            onPartial: partialCallback,
            onSpawn: { pid in
                let disposition = CommandTaskRegistry.shared.recordSpawn(key, pid: pid)
                if disposition == .killImmediately {
                    // Stop landed between spawn and this callback: signal only
                    // this child's process group (it is a host process, NOT an
                    // iSH guest pid).
                    handle.cancel()
                } else if disposition == .accepted {
                    Task { @MainActor [weak self] in self?.syncRunningCommandSlot() }
                }
            }
        )

        // The child runs on a background queue; a cancelled tool task (the stop
        // button) terminates the whole process group instead of leaking it.
        let result: DeviceShellExecutor.Result = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<DeviceShellExecutor.Result, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    let outcome = DeviceShellExecutor.run(command, timeout: timeout, handle: handle,
                                                          onLine: box.line, onPartial: box.partial,
                                                          onSpawn: box.spawned)
                    continuation.resume(returning: outcome)
                }
            }
        } onCancel: {
            handle.cancel()
        }

        let finalState: CommandTaskState = result.timedOut
            ? .timedOut : (Task.isCancelled || handle.isCancelled ? .cancelled : .completed)
        CommandTaskRegistry.shared.finish(key, state: finalState, exitCode: result.exitCode)
        if result.timedOut { _ = CommandTaskRegistry.shared.markTimedOut(key) }
        if runningCommandPid == handle.currentPid {
            runningCommandPid = 0
            commandStartTime = nil
        }
        syncRunningCommandSlot()
        var output = Self.sanitizeTerminalOutput(result.output)
        if result.timedOut {
            output += "\n\n[device-shell] Command timed out after \(Int(timeout))s — "
                + "SIGTERM then SIGKILL sent to the process group. Partial output above."
        }
        output = Self.clampToolOutput(output)
        logger.info("[DeviceShell] done exit=\(result.exitCode) timedOut=\(result.timedOut) "
            + "ms=\(Int(Date().timeIntervalSince(started) * 1000)) "
            + "commandBytes=\(command.utf8.count) outputBytes=\(result.output.utf8.count)")
        return CommandResult(output: output, exitCode: result.exitCode)
    }

    /// Hybrid-mode gate: does the first executable word of `command` resolve on
    /// the DEVICE's PATH? `command -v` is run by a real device shell, so it
    /// honours the same PATH the command itself will get.
    nonisolated static func deviceCommandAvailable(_ command: String, timeout: TimeInterval,
                                                    sessionId: String? = nil) async -> Bool {
        // [T-hybrid-routing] A command whose first word cannot be resolved
        // statically (`$VAR`, a glob, a subshell) runs on the device: hybrid
        // mode is device-first, and a real "not found" (exit 127) still
        // retries in Linux through deviceFallbackReason. Answering false here
        // made the same kind of command land on Darwin one time and on
        // Alpine the next, depending only on how it was spelled.
        guard let word = DeviceShellExecutor.firstExecutableWord(command) else { return true }
        if DeviceShellExecutor.shellBuiltins.contains(word) { return true }

        let probe = "command -v " + DeviceShellExecutor.shellQuote(word) + " >/dev/null 2>&1"
        // R19 E4: the hybrid availability probe used to run with no registry
        // entry at all. Track it as a `.probe` job so it is visible, stoppable
        // and reclaimed like any other device shell task.
        let probeJobId = ShellToolTaskContext.jobId ?? "probe:\(UUID().uuidString)"
        let probeKey = CommandTaskRegistry.shared.begin(
            jobId: probeJobId, sessionId: sessionId, source: .probe,
            title: "device probe", timeout: max(2.0, timeout))
        let box = DeviceShellCallbackBox(onLine: { _ in }, onPartial: { _ in })
        let handle = DeviceShellProcessHandle()
        CommandTaskRegistry.shared.attachCancellation(probeKey) { handle.cancel() }
        let outcome: DeviceShellExecutor.Result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let result = DeviceShellExecutor.run(probe, timeout: max(2.0, timeout), handle: handle,
                                                         onLine: box.line, onPartial: box.partial)
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            handle.cancel()
        }
        CommandTaskRegistry.shared.finish(probeKey,
            state: outcome.timedOut ? .timedOut : (handle.isCancelled ? .cancelled : .completed), exitCode: outcome.exitCode)
        if outcome.timedOut { _ = CommandTaskRegistry.shared.markTimedOut(probeKey) }
        return outcome.exitCode == 0
    }

    /// Hybrid-only triage of a finished device run: does the exit status mean
    /// "this binary is not runnable here"?
    ///
    ///   127  the shell could not find the command
    ///   126  found but not executable / EACCES
    ///    -1  posix_spawn itself failed (EPERM in a sandbox, ENOENT for the shell)
    ///
    /// Everything else — including a genuine `exit 1` from the program — is
    /// returned as-is: falling back on every non-zero status would silently run
    /// a failing device command a second time in a different environment.
    nonisolated static func deviceFallbackReason(_ result: CommandResult) -> String? {
        switch result.exitCode {
        case 127:
            return "command not found on the device (exit 127)"
        case 126:
            return "command not executable on the device (exit 126)"
        case -1:
            return "the device shell could not be spawned"
        default:
            return nil
        }
    }

    /// Shared head+tail clamp for tool output. Extracted from `runRaw` so the
    /// device route reports truncation in exactly the same words.
    static func clampToolOutput(_ output: String) -> String {
        let limit = Self.kMaxToolResultChars
        let totalChars = output.count
        guard totalChars > limit else { return output }

        // Count LF bytes (including CRLF and trailing LF) without allocating lines.
        var totalLines = 1
        for byte in output.utf8 where byte == 0x0A { totalLines += 1 }
        let separator = "\n\n...\n\n"
        let notice = "\n\n[OUTPUT TRUNCATED] Middle omitted (\(totalChars) chars, \(totalLines) lines total)."
            + "\nIf the source file is known, use file_read for the missing section."
            + " Do not repeat commands with side effects."

        // Leave room for route/fallback labels added after this clamp.
        let labelReserve = 256
        let budget = limit - labelReserve - separator.count - notice.count
        let head = output.prefix(budget / 2)
        let tail = output.suffix(budget - budget / 2)
        return String(head) + separator + String(tail) + notice
    }
}

// MARK: - [T-builtin-shell] Built-in device shell (ios_system)

/// A shell that ships inside the app, for devices whose filesystem has no
/// /bin/sh at all (TrollStore without a jailbreak). It is holzschu's
/// ios_system — the command library behind a-Shell: ls, cp, mv, rm, cat,
/// grep, sed, awk, find, tar, gzip, chmod, du, … run in-process, with pipes,
/// redirections and `&&` / `||`. The CI packaging step copies its frameworks
/// into the bundle and writes `commandDictionary.plist` next to them; when
/// they are absent (a build without that step) `isAvailable` is false and
/// every caller keeps its previous behaviour.
///
/// Commands run as the app's own user, inside whatever the app's signature
/// allows: with the TrollStore entitlements that is the whole filesystem.
/// ios_system keeps process-wide state, so runs are serialised.
enum BuiltinDeviceShell {
    private typealias SystemFn = @convention(c) (UnsafePointer<CChar>) -> Int32
    private typealias ExecutableFn = @convention(c) (UnsafePointer<CChar>) -> Int32
    private typealias SetStreamsFn = @convention(c) (UnsafeMutablePointer<FILE>?, UnsafeMutablePointer<FILE>?, UnsafeMutablePointer<FILE>?) -> Void
    private typealias VoidFn = @convention(c) () -> Void
    private typealias KillFn = @convention(c) () -> Int32
    private typealias SessionFn = @convention(c) (UnsafeRawPointer) -> Void

    private struct API: @unchecked Sendable {
        let system: SystemFn
        let executable: ExecutableFn
        let setStreams: SetStreamsFn
        let kill: KillFn
        let switchSession: SessionFn
    }

    private static let runQueue = DispatchQueue(label: "minis.builtin-shell")
    private static let lock = NSLock()
    nonisolated(unsafe) private static var loaded: API?
    nonisolated(unsafe) private static var loadAttempted = false
    /// ios_system compares session ids with strcmp: a C string that lives forever.
    nonisolated(unsafe) private static let sessionName: UnsafeMutablePointer<CChar> = strdup("minis-builtin")

    /// Why the built-in shell could not load (nil when it loaded or was never tried).
    nonisolated(unsafe) private(set) static var loadError: String?

    /// True when the bundled ios_system frameworks loaded.
    static var isAvailable: Bool { api() != nil }

    private static func api() -> API? {
        lock.lock(); defer { lock.unlock() }
        if loadAttempted { return loaded }
        loadAttempted = true
        guard let frameworks = Bundle.main.privateFrameworksPath,
              FileManager.default.fileExists(atPath: Bundle.main.bundlePath + "/commandDictionary.plist"),
              let handle = dlopen(frameworks + "/ios_system.framework/ios_system", RTLD_NOW | RTLD_GLOBAL),
              let system = dlsym(handle, "ios_system"),
              let executable = dlsym(handle, "ios_executable"),
              let setStreams = dlsym(handle, "ios_setStreams"),
              let initialize = dlsym(handle, "initializeEnvironment"),
              let kill = dlsym(handle, "ios_kill"),
              let switchSession = dlsym(handle, "ios_switchSession") else {
            let reason: String
            if Bundle.main.privateFrameworksPath.map({ !FileManager.default.fileExists(atPath: $0 + "/ios_system.framework/ios_system") }) ?? true {
                reason = "ios_system.framework is not in this build"
            } else if !FileManager.default.fileExists(atPath: Bundle.main.bundlePath + "/commandDictionary.plist") {
                reason = "commandDictionary.plist is missing"
            } else if let error = dlerror() {
                reason = String(cString: error)
            } else {
                reason = "a required symbol is missing"
            }
            loadError = reason
            NSLog("[BuiltinShell] not available: %@", reason)
            return nil
        }
        unsafeBitCast(initialize, to: VoidFn.self)()
        // Tool output is plain text: no ANSI colours from ls.
        unsetenv("CLICOLOR")
        let api = API(system: unsafeBitCast(system, to: SystemFn.self),
                      executable: unsafeBitCast(executable, to: ExecutableFn.self),
                      setStreams: unsafeBitCast(setStreams, to: SetStreamsFn.self),
                      kill: unsafeBitCast(kill, to: KillFn.self),
                      switchSession: unsafeBitCast(switchSession, to: SessionFn.self))
        loaded = api
        NSLog("[BuiltinShell] ios_system loaded")
        return api
    }

    /// Does the built-in shell know the first command of `command`?
    static func knows(_ command: String) -> Bool {
        guard let api = api(), let word = DeviceShellExecutor.firstExecutableWord(command) else { return false }
        return word.withCString { api.executable($0) } != 0
    }

    /// Splits on top-level `;` and newlines (ios_system itself handles pipes,
    /// redirections, `&&` and `||`, but not `;`).
    static func statements(_ command: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        for character in command {
            if escaped { current.append(character); escaped = false; continue }
            if character == "\\" { current.append(character); escaped = true; continue }
            if let active = quote {
                if character == active { quote = nil }
                current.append(character)
                continue
            }
            if character == "'" || character == "\"" { quote = character; current.append(character); continue }
            if character == ";" || character == "\n" {
                let trimmed = current.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { parts.append(trimmed) }
                current = ""
                continue
            }
            current.append(character)
        }
        let trimmed = current.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { parts.append(trimmed) }
        return parts
    }

    /// Runs `command` and returns its merged stdout/stderr and exit status.
    /// Blocking — call off the main thread.
    static func run(_ command: String, timeout: TimeInterval, handle: DeviceShellProcessHandle? = nil) -> (output: String, exitCode: Int) {
        guard let api = api() else {
            return ("Error: the built-in shell is not available in this build.", 127)
        }
        return runQueue.sync {
            let outPath = NSTemporaryDirectory() + "minis-builtin-\(UUID().uuidString).out"
            guard let out = fopen(outPath, "w+"), let input = fopen("/dev/null", "r") else {
                return ("Error: could not open the built-in shell's output file.", 1)
            }
            defer { try? FileManager.default.removeItem(atPath: outPath) }

            api.switchSession(UnsafeRawPointer(sessionName))
            api.setStreams(input, out, out)
            if FileManager.default.changeCurrentDirectoryPath(DeviceShellExecutor.workingDirectory) == false {
                _ = FileManager.default.changeCurrentDirectoryPath(NSHomeDirectory())
            }

            final class StatusBox: @unchecked Sendable { var value: Int32 = 0 }
            let status = StatusBox()
            let done = DispatchSemaphore(value: 0)
            let statements = Self.statements(command)
            var timedOut = false
            let worker = Thread {
                for statement in statements {
                    status.value = statement.withCString { api.system($0) }
                }
                done.signal()
            }
            worker.stackSize = 8 << 20
            worker.start()
            let deadline = Date().addingTimeInterval(timeout)
            while done.wait(timeout: .now() + 0.2) == .timedOut {
                if Date() >= deadline || handle?.isCancelled == true {
                    timedOut = Date() >= deadline
                    _ = api.kill()
                    _ = done.wait(timeout: .now() + 2)
                    break
                }
            }
            fflush(out)
            fclose(out)
            fclose(input)
            var output = (try? String(contentsOfFile: outPath, encoding: .utf8))
                ?? (FileManager.default.contents(atPath: outPath).map { String(decoding: $0, as: UTF8.self) } ?? "")
            if timedOut {
                output += "\n\n[builtin-shell] Command timed out after \(Int(timeout))s and was stopped."
            }
            return (output, timedOut ? 124 : Int(status.value))
        }
    }
}

// MARK: - [T-signing-entitlements] What this install was actually signed with

/// Reads the entitlements embedded in this app's own code signature (the
/// LC_CODE_SIGNATURE super-blob of the main executable). Whatever was asked
/// for at build time, these are the privileges the installer kept: TrollStore
/// keeps the .tipa's, while a sideload signer, or TrollStore given the plain
/// IPA, leaves none of the private ones. iOS grants nothing at run time beyond
/// this list, so it is the first thing to look at when system access fails.
enum SigningEntitlements {
    static let current: [String: Any] = load()

    static func has(_ key: String) -> Bool {
        (current[key] as? Bool) == true || current[key] is String
    }

    static var noSandbox: Bool { has("com.apple.private.security.no-sandbox") }
    static var platformApplication: Bool { has("platform-application") }
    static var personaManagement: Bool { has("com.apple.private.persona-mgmt") }

    private static func load() -> [String: Any] {
        guard let path = Bundle.main.executablePath,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) else { return [:] }
        func le32(_ o: Int) -> UInt32? {
            guard o >= 0, o + 4 <= data.count else { return nil }
            return data.subdata(in: o..<o + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
        }
        func be32(_ o: Int) -> UInt32? { le32(o).map { $0.byteSwapped } }

        // Thin arm64 binary, or the arm64 slice of a fat one.
        var base = 0
        if be32(0) == 0xCAFEBABE, let n = be32(4) {
            for i in 0..<Int(n) {
                let entry = 8 + i * 20
                if be32(entry) == 0x0100000C, let off = be32(entry + 8) { base = Int(off); break }
            }
        }
        guard le32(base) == 0xFEEDFACF, let ncmds = le32(base + 16) else { return [:] }
        var cursor = base + 32
        for _ in 0..<Int(ncmds) {
            guard let cmd = le32(cursor), let size = le32(cursor + 4), size > 0 else { break }
            if cmd == 0x1D, let dataOff = le32(cursor + 8) {   // LC_CODE_SIGNATURE
                let blob = base + Int(dataOff)
                guard be32(blob) == 0xFADE0CC0, let count = be32(blob + 8) else { return [:] }
                for i in 0..<Int(count) {
                    guard let off = be32(blob + 12 + i * 8 + 4) else { continue }
                    let entry = blob + Int(off)
                    guard be32(entry) == 0xFADE7171, let length = be32(entry + 4), length > 8,
                          entry + Int(length) <= data.count else { continue }
                    let xml = data.subdata(in: (entry + 8)..<(entry + Int(length)))
                    return (try? PropertyListSerialization.propertyList(from: xml, format: nil)) as? [String: Any] ?? [:]
                }
                return [:]
            }
            cursor += Int(size)
        }
        return [:]
    }
}

// MARK: - [T-linux-device-bridge] minis-device

/// Backs the `minis-device` command of the app's Linux environment
/// (DeviceOffload.m). iSH only runs Linux ELF binaries, so in device / hybrid
/// mode a Linux script could read the device's files at /var/minis/device but
/// could not run one of the device's own programs. `minis-device <command>`
/// hands that command line to the device shell (or the built-in shell when the
/// device has none) and returns what it printed and its exit status.
///
/// Gated on the user's runtime-environment choice: in App mode nothing in the
/// Linux environment reaches the device, as before.
@objc public final class DeviceExecOffloadBridge: NSObject {
    private static let lock = NSLock()
    private static var running: [DeviceShellProcessHandle] = []

    /// Blocking; called on the iSH guest thread, never on main.
    /// Returns `output` (String) and `exitCode` (Int).
    @objc public static func run(_ command: String, timeout: Double) -> NSDictionary {
        guard AgentRunEnvironment.usesDeviceShell else {
            return ["output": "minis-device: the runtime environment is App, so the Linux side cannot reach the device. "
                        + "Choose Device or Hybrid in Settings > Tools > Runtime Environment.\n",
                    "exitCode": 126]
        }
        let handle = DeviceShellProcessHandle()
        lock.lock(); running.append(handle); lock.unlock()
        defer {
            lock.lock(); running.removeAll { $0 === handle }; lock.unlock()
        }
        let info = DeviceEnvironmentInfo.shared
        if info.supportsDeviceShell, DeviceShellExecutor.hasShell {
            let result = DeviceShellExecutor.run(command, timeout: timeout, handle: handle,
                                                 onLine: { _ in }, onPartial: { _ in })
            var output = result.output
            if result.timedOut {
                output += "\nminis-device: timed out after \(Int(timeout))s, the process group was stopped.\n"
            }
            return ["output": output, "exitCode": result.exitCode]
        }
        if BuiltinDeviceShell.isAvailable {
            let result = BuiltinDeviceShell.run(command, timeout: timeout, handle: handle)
            return ["output": result.output, "exitCode": result.exitCode]
        }
        return ["output": "minis-device: no device shell is reachable"
                    + (info.isSandboxed ? " (this install is still sandboxed)" : "")
                    + " and the built-in shell is unavailable.\n",
                "exitCode": 127]
    }

    /// Ctrl-C / kill on the Linux side: stop whatever the device is running
    /// for `minis-device`. Safe from any thread.
    @objc public static func cancelAll() {
        lock.lock()
        let handles = running
        lock.unlock()
        handles.forEach { $0.cancel() }
    }
}
