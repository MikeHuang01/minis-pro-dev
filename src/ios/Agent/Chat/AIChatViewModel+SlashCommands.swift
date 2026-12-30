import Foundation
#if os(iOS)
import UIKit // TEMP R22 CHECK — remove with the two marked blocks below.
#endif

// MARK: - Slash Commands

extension AIChatViewModel {

    struct SlashCommand: Identifiable {
        let id: String
        let icon: String
        let title: String
        let subtitle: String
        /// True when this row comes from a user-installed Skill (vs. one of
        /// the built-in commands). Skill rows fill the composer with
        /// "/<name>" on tap and dismiss the menu — the actual SKILL.md
        /// reading + invocation happens model-side once the message is
        /// sent (via the skillPromptFragment injection in runAgentLoop).
        let isSkill: Bool
        /// True when this row comes from a configured MCP server. Like skill
        /// rows, MCP rows are a typing aid: tap fills the composer with
        /// "/<name>" — the actual discovery/invocation happens model-side via
        /// minis-mcp-cli once the message is sent. Separate flag from isSkill so
        /// the picker can tag/icon them distinctly ([mcp] / wrench).
        let isMCP: Bool

        init(id: String, icon: String, title: String, subtitle: String, isSkill: Bool = false, isMCP: Bool = false) {
            self.id = id
            self.icon = icon
            self.title = title
            self.subtitle = subtitle
            self.isSkill = isSkill
            self.isMCP = isMCP
        }
    }

    static let availableSlashCommands: [SlashCommand] = [
        SlashCommand(id: "clear", icon: "trash", title: "Clear",
                     subtitle: AppLocalized("Clear all messages in this session")),
        SlashCommand(id: "compact", icon: "arrow.down.right.and.arrow.up.left", title: "Compact",
                     subtitle: AppLocalized("Compress conversation history into summary")),
        SlashCommand(id: "memory", icon: "brain.head.profile", title: "Memory",
                     subtitle: AppLocalized("Toggle memory writes on/off (reads unaffected)")),
        SlashCommand(id: "thinking", icon: "lightbulb", title: "Thinking",
                     subtitle: AppLocalized("Toggle deep thinking mode on/off")),
        // [T-turn-checkpoints]
        SlashCommand(id: "undo", icon: "arrow.uturn.backward", title: "Undo",
                     subtitle: AppLocalized("Undo the workspace file changes of the last turn")),
    ]

    /// Show slash menu without replacing existing input text.
    ///
    /// Two modes:
    /// 1. Input is empty → set text to "/" so the existing
    ///    `updateSlashMenuState()` text-driven path opens the menu naturally.
    /// 2. Input already has text → save text + caret, then PREPEND "/ "
    ///    (slash + space) to the front so the visible composer looks like
    ///    the user just typed `/` at the start, then place the caret right
    ///    after the slash so the slash menu's text-driven filter sees an
    ///    empty filter. On dismiss / execute we strip the "/ " back off
    ///    and restore the saved caret (see dismissSlashMenu /
    ///    executeSlashCommand).
    func showSlashMenuOverInput() {
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            inputText = "/"
            // updateSlashMenuState() in inputText didSet flips showSlashMenu
        } else {
            // Save original state.
            savedInputBeforeSlash = inputText
            savedCaretBeforeSlash = inputCaret
            // Prepend "/ " so the cursor visually anchors at start and the
            // composer reads "/<user’s text>" with a single space separator.
            inputText = "/ " + inputText
            // Caret right after the slash so the user types in the menu's
            // filter slot (and the standard text-driven menu logic kicks in
            // — same as if they had typed `/` at the start themselves).
            pendingCaret = 1
            showSlashMenu = true
            slashFilter = ""
            slashMenuSelectedIndex = -1
        }
    }

    /// Dismiss slash menu, restoring saved input + caret if any. Strips the
    /// "/ " prefix that `showSlashMenuOverInput` injected.
    func dismissSlashMenu() {
        if let saved = savedInputBeforeSlash {
            inputText = saved
            if let caret = savedCaretBeforeSlash {
                pendingCaret = caret
            }
            savedInputBeforeSlash = nil
            savedCaretBeforeSlash = nil
        } else {
            inputText = ""
        }
        showSlashMenu = false
        slashMenuSelectedIndex = -1
    }

    /// Update slash menu state based on current input text.
    func updateSlashMenuState() {
        let text = inputText
        // Over-input mode: composer reads `/<typed-filter> <saved-text>`
        // (see showSlashMenuOverInput). Filter is the token between the
        // leading "/" and the first whitespace — anything after that
        // belongs to the user's saved prompt and must NOT participate in
        // the filter or the menu would search "/<filter> <saved-text>"
        // verbatim and never match.
        if savedInputBeforeSlash != nil {
            guard text.hasPrefix("/") else {
                // The "/" got deleted — close the menu without restoring.
                showSlashMenu = false
                slashMenuSelectedIndex = -1
                return
            }
            let afterSlash = text.dropFirst()
            // First whitespace marks the end of the filter token. If the
            // user typed nothing yet the composer is exactly "/ <saved>",
            // so afterSlash starts with a space → filter is "".
            let filterEnd = afterSlash.firstIndex(where: { $0.isWhitespace }) ?? afterSlash.endIndex
            slashFilter = String(afterSlash[..<filterEnd])
            showSlashMenu = true
            return
        }
        if text.hasPrefix("/") && !text.contains("\n") && text.count < 30 {
            showSlashMenu = true
            slashFilter = String(text.dropFirst())
            slashMenuSelectedIndex = -1
        } else {
            showSlashMenu = false
            slashMenuSelectedIndex = -1
        }
    }

    /// Move slash menu selection up.
    func slashMenuUp() {
        let count = filteredSlashCommands.count
        guard count > 0 else { return }
        if slashMenuSelectedIndex <= 0 {
            slashMenuSelectedIndex = count - 1
        } else {
            slashMenuSelectedIndex -= 1
        }
    }

    /// Move slash menu selection down.
    func slashMenuDown() {
        let count = filteredSlashCommands.count
        guard count > 0 else { return }
        if slashMenuSelectedIndex >= count - 1 {
            slashMenuSelectedIndex = 0
        } else {
            slashMenuSelectedIndex += 1
        }
    }

    /// Execute the currently selected slash command, if any.
    /// Returns true if a command was executed.
    func executeSelectedSlashCommand() -> Bool {
        let commands = filteredSlashCommands
        guard slashMenuSelectedIndex >= 0, slashMenuSelectedIndex < commands.count else { return false }
        executeSlashCommand(commands[slashMenuSelectedIndex])
        return true
    }

    /// Filter available slash commands by current filter text, with dynamic subtitles.
    /// Built-in commands come first; user-installed Skills are appended as
    /// dynamic rows so typing "/feedback" picks up an installed `feedback`
    /// skill, etc. Disabled skills are intentionally hidden — toggling a
    /// skill off in Settings hides it from the slash menu without losing
    /// the install. [T-skill-slash a88ea8f9]
    var filteredSlashCommands: [SlashCommand] {
        let filter = slashFilter.lowercased()
        var commands = Self.availableSlashCommands.map { cmd -> SlashCommand in
            if cmd.id == "memory" {
                let status = memoryEnabled ? "on" : "off"
                return SlashCommand(id: cmd.id, icon: cmd.icon, title: cmd.title, subtitle: "Writes \(status) — tap to toggle")
            }
            return cmd
        }
        // Append enabled skills as slash entries.
        // - id is namespaced ("skill:<uuid>") so it never collides with a
        //   built-in id.
        // - title is the raw skill name (used both as the displayed label
        //   and as the literal that gets typed into the composer).
        // - subtitle is the skill description (or version fallback).
        // Session-scoped enable wins over the global default — a user can
        // re-enable a skill for THIS chat even when it's globally off, and
        // vice versa. Mirrors SkillStore.isEnabledForSession's precedence:
        // session override → global isEnabled. Falls back to the global
        // value for draft / not-yet-persisted sessions (sessionId == nil).
        // [T-session-skill-toggle-override-global-ios]
        let currentSessionId = self.sessionId
        let skillRows: [SlashCommand] = SkillStore.shared.skills
            .filter { skill in
                guard let sid = currentSessionId else { return skill.isEnabled }
                return SkillStore.shared.isEnabledForSession(skill.id, sessionId: sid)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { skill in
                // [T-skill-yaml-block-scalar] Strip residual YAML block
                // scalar indicators (`>-`, `|-`, `>+`, `|+`, bare `>` /
                // `|`) that older SkillStore.parse versions left in the
                // stored description. Without this, existing cached
                // skills with `description: >-` continue to render the
                // raw token in the slash picker until re-imported.
                var desc = skill.description.trimmingCharacters(in: .whitespacesAndNewlines)
                if desc.first == "|" || desc.first == ">" {
                    let rest = desc.dropFirst()
                    if rest.isEmpty || rest.allSatisfy({ $0 == "-" || $0 == "+" || $0.isNumber }) {
                        desc = ""
                    }
                }
                let sub = desc.isEmpty ? "Skill · v\(skill.version)" : desc
                return SlashCommand(
                    id: "skill:\(skill.id)",
                    icon: "puzzlepiece.extension",
                    title: skill.name,
                    subtitle: sub,
                    isSkill: true
                )
            }
        commands.append(contentsOf: skillRows)

        // [T-mcp-integration-ios] MCP server rows. Like skills, these are a
        // typing aid (tap fills "/<name>"). ALL configured servers appear (not
        // just the Top-20 prompt-injection set), but session-disabled ones are
        // hidden — respecting the per-session override, mirroring skill rows.
        let mcpRows: [SlashCommand] = MCPStore.shared.servers
            .filter { server in
                guard let sid = currentSessionId else { return server.enabled }
                return MCPStore.shared.isEnabledForSession(server.id, sessionId: sid)
            }
            .sorted { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
            .map { server in
                let note = (server.note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let sub = note.isEmpty ? "MCP · \(server.isSTDIO ? "STDIO" : "HTTP")" : note
                return SlashCommand(
                    id: "mcp:\(server.id)",
                    icon: "wrench.and.screwdriver",
                    title: server.id,
                    subtitle: sub,
                    isMCP: true
                )
            }
        commands.append(contentsOf: mcpRows)

        if filter.isEmpty {
            // [T-slash-picker-recent] Default `/` view: top 100 by
            // recency. Builtins keep priority — they always appear in
            // their canonical order ahead of skills, and skills get
            // sorted within their own block by most-recently-used
            // (unused skills fall back to alphabetical via the existing
            // sort above). Cap raised 20 → 100 so users with large
            // skill libraries can scroll the full set without first
            // typing a filter.
            let usage = slashCommandUsage()
            let builtins = commands.filter { !$0.isSkill && !$0.isMCP }
            let skills = commands.filter { $0.isSkill }
            let mcps = commands.filter { $0.isMCP }
            let rankByUsage: ([SlashCommand]) -> [SlashCommand] = { rows in
                rows.sorted { a, b in
                    let ta = usage[a.id] ?? 0
                    let tb = usage[b.id] ?? 0
                    if ta != tb { return ta > tb }
                    return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
                }
            }
            return Array((builtins + rankByUsage(skills) + rankByUsage(mcps)).prefix(100))
        }
        return commands.filter { $0.title.lowercased().contains(filter) }
    }

    /// [T-slash-picker-recent] Per-slash-command last-used timestamp,
    /// loaded from UserDefaults. Map: `[command.id: unixSeconds]`.
    /// Capped at 200 entries so it doesn't grow unbounded over the
    /// lifetime of the install.
    private static let slashUsageDefaultsKey = "chat.slashUsage"
    private func slashCommandUsage() -> [String: Double] {
        (UserDefaults.standard.dictionary(forKey: Self.slashUsageDefaultsKey) as? [String: Double]) ?? [:]
    }
    private func recordSlashCommandUsage(id: String) {
        var usage = slashCommandUsage()
        usage[id] = Date().timeIntervalSince1970
        if usage.count > 200 {
            // Keep the most recent 200 entries — drop the oldest first.
            let keep = usage.sorted { $0.value > $1.value }.prefix(200)
            usage = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        UserDefaults.standard.set(usage, forKey: Self.slashUsageDefaultsKey)
    }

    /// Tab autocomplete: fill the selected (or only) command into the input
    /// field. Tab = FILL, never execute — but the insertion semantics mirror
    /// the tap path (executeSlashCommand's skill/MCP branch) exactly:
    /// trailing space so the user can type immediately, verbatim title (the
    /// send path lowercases+trims when matching built-ins), the
    /// savedInputBeforeSlash flavor preserved, and the picker dismissed.
    /// [T-ios-slash-tab-autocomplete-dismiss-space] Previously this assigned
    /// "/<title>" with no space and left showSlashMenu untouched — the new
    /// inputText still matched the filter, so updateSlashMenuState (inputText
    /// didSet) kept the panel open over the filled composer.
    func slashMenuAutocomplete() {
        let commands = filteredSlashCommands
        guard !commands.isEmpty else { return }
        // If a specific item is selected, use it; otherwise use the first match
        let idx = (slashMenuSelectedIndex >= 0 && slashMenuSelectedIndex < commands.count)
            ? slashMenuSelectedIndex : 0
        let cmd = commands[idx]
        if let saved = savedInputBeforeSlash {
            // Menu was opened over existing text: replace the injected "/ "
            // prefix with "/<name> " and land the caret right after it,
            // keeping the user's original prompt behind the caret.
            let prefix = "/\(cmd.title) "
            inputText = prefix + saved
            pendingCaret = prefix.count
            savedInputBeforeSlash = nil
            savedCaretBeforeSlash = nil
        } else {
            inputText = "/\(cmd.title) "
        }
        // AFTER the inputText assignment — its didSet re-evaluates the menu
        // state and would re-show the panel otherwise.
        showSlashMenu = false
        slashMenuSelectedIndex = -1
        requestComposerFocusSignal.send()
    }

    /// Check if the input text is a slash command and execute it instead of sending.
    /// Returns true if a command was matched and executed.
    func tryExecuteInputAsSlashCommand() -> Bool {
        // BEGIN TEMP R22 CHECK — only the local composer's Send path calls here.
        // Never register a picker/skill/tool or fall through to the model on denial.
        #if os(iOS)
        if inputText == "/r22check" {
            guard r22CheckEligible, savedInputBeforeSlash == nil,
                  savedCaretBeforeSlash == nil, !voiceUsedInComposition,
                  let presenter = R22LocalCheck.presenter(), R22LocalCheck.current == nil else { return true }
            inputText = ""
            showSlashMenu = false
            slashMenuSelectedIndex = -1
            R22LocalCheck().start(owner: self, presenter: presenter)
            return true
        }
        #endif
        // END TEMP R22 CHECK
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("/") else { return false }
        let name = String(text.dropFirst()).lowercased()
        guard let cmd = Self.availableSlashCommands.first(where: { $0.title.lowercased() == name }) else {
            return false
        }
        executeSlashCommand(cmd)
        return true
    }

    func executeSlashCommand(_ cmd: SlashCommand) {
        // [T-slash-picker-recent] Record this use so the default `/`
        // picker (no filter) can rank by recency. Stored as
        // [id: lastUsedUnix] in UserDefaults — sub-ms, no persistence
        // ceremony, survives app restarts. Tag/no-op rows like
        // /memory and /thinking still count because the user *did*
        // pick them; ranking by raw pick count is the right signal.
        recordSlashCommandUsage(id: cmd.id)
        // [T-skill-slash a88ea8f9] Skill rows are not directly executable
        // here — they're a typing aid. Tap → fill composer with "/<name>"
        // and dismiss the menu so the user can hit Send (the actual SKILL.md
        // ingestion + behavior happens model-side via the existing
        // skillPromptFragment injection in runAgentLoop). DO NOT clear
        // savedInputBeforeSlash here — that flag isn't relevant to the
        // skill path (the menu was opened by typing "/", not by the "/"
        // button over existing text).
        if cmd.isSkill || cmd.isMCP {
            // Skill / MCP insertion has two flavors:
            //
            // 1. Menu was opened over EXISTING text (savedInputBeforeSlash
            //    non-nil) — the user already had something typed. Replace
            //    the leading "/ " injected by showSlashMenuOverInput() with
            //    "/<skill> ", so the final text reads
            //    "/<skill> <originalText>" and the caret lands at the end
            //    of "/<skill> ", which is right before the original text.
            //    The user can keep typing in front of the original prompt
            //    or move the caret as they like.
            //
            // 2. Menu opened with EMPTY input — original behavior: replace
            //    the whole composer with "/<skill> " so the user can type
            //    their question right after.
            //
            // Trailing space in both: caret lands after a delimiter so the
            // user can immediately type without backspacing off the name.
            if let saved = savedInputBeforeSlash {
                let prefix = "/\(cmd.title) "
                inputText = prefix + saved
                pendingCaret = prefix.count
                savedInputBeforeSlash = nil
                savedCaretBeforeSlash = nil
            } else {
                inputText = "/\(cmd.title) "
            }
            showSlashMenu = false
            slashMenuSelectedIndex = -1
            requestComposerFocusSignal.send()
            return
        }
        // Restore saved input + caret if slash menu was opened over
        // existing text (drops the "/ " prefix injected by
        // showSlashMenuOverInput). For built-in executable commands —
        // /compact, /memory, /clear — the original text is preserved
        // exactly so the user doesn't lose their in-progress prompt.
        if let saved = savedInputBeforeSlash {
            inputText = saved
            if let caret = savedCaretBeforeSlash {
                pendingCaret = caret
            }
            savedInputBeforeSlash = nil
            savedCaretBeforeSlash = nil
        } else {
            inputText = ""
        }
        showSlashMenu = false
        slashMenuSelectedIndex = -1
        switch cmd.id {
        case "compact":
            compactAll()
        case "memory":
            guard MemoryAccessPolicy.globalEnabled else {
                appendSystemInfo(AppLocalized("memory_global_off"), icon: "brain.head.profile")
                return
            }
            guard memoryPreferenceReady else {
                appendSystemInfo(AppLocalized("Loading..."), icon: "brain.head.profile")
                return
            }
            setSessionMemoryEnabled(!sessionMemoryEnabled)
            let status = memoryEnabled ? AppLocalized("On") : AppLocalized("Off")
            appendSystemInfo(AppLocalized("memory_session_enabled") + ": " + status, icon: "brain.head.profile")
        case "clear":
            clearChatConfirmRequested = true
        case "undo":
            undoLastTurnFiles()
        default:
            break
        }
    }
}

// BEGIN TEMP R22 CHECK — delete this whole block after the device-test build.
#if os(iOS)
private extension AIChatViewModel {
    var r22CheckEligible: Bool {
        UIApplication.shared.applicationState == .active && !isProcessing && !isHelper
            && !r20WillUsePrivateStorage && !r20BurnEnabled && remoteDeviceId == nil
            && !programmaticSilentTurn && programmaticTurnOrigin == nil
            && pendingSendText == nil && promptQueue.isEmpty
            && attachments.isEmpty && pastedTexts.isEmpty
    }
}

@MainActor private final class R22LocalCheck {
    static var current: R22LocalCheck?
    private weak var owner: AIChatViewModel?
    private weak var host: UIViewController?
    private let startTime = DispatchTime.now()
    private var before = ""
    private var runtime = ["NA", "NA"]
    private var results = [String](repeating: "NA", count: 8)
    private var milliseconds: [Double] = []
    private var stage = -1 // -1/8: global runtime snapshots; 0...7: fixed guest probes
    private var stepDeadline: Task<Void, Never>?
    private static let worker = DispatchQueue(label: "minis.r22.localCheck", qos: .utility)
    private var backgroundObserver: NSObjectProtocol?
    private var deadline: Task<Void, Never>?

    // Only the fixed executable and argv below cross the guest boundary. Never
    // take a command, script, environment or path from the chat or a model.
    private final class Probe: @unchecked Sendable {
        let token = ISHShellJobToken()
        func stop() { DispatchQueue.global(qos: .utility).async { self.token.stop() } }
    }
    private var probe: Probe?

    static func presenter() -> UIViewController? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap { $0.windows }.filter { $0.isKeyWindow && !$0.isHidden }
        guard windows.count == 1, var top = windows.first?.rootViewController else { return nil }
        while let next = top.presentedViewController { top = next }
        guard !(top is UIAlertController), !top.isBeingDismissed, top.viewIfLoaded?.window != nil else { return nil }
        return top
    }

    private func resources() -> String {
        let info = ProcessInfo.processInfo
        let thermal: String
        switch info.thermalState {
        case .nominal: thermal = "正常"
        case .fair: thermal = "轻度"
        case .serious: thermal = "严重"
        case .critical: thermal = "临界"
        @unknown default: thermal = "未知"
        }
        let device = UIDevice.current
        let monitoring = device.isBatteryMonitoringEnabled
        if !monitoring { device.isBatteryMonitoringEnabled = true }
        defer { if !monitoring { device.isBatteryMonitoringEnabled = false } }
        let level = device.batteryLevel
        let battery = level >= 0 ? "\(Int((level * 100).rounded()))%" : "NA"
        let memory = DeviceInfo.availableMemory
        let footprint = SessionCacheCostPolicy.ProcessFootprint.currentBytes().map {
            String(format: "%.1f", Double($0) / 1_048_576)
        } ?? "NA"
        let available = memory > 0 ? String(memory / 1_048_576) : "NA"
        return "热状态 \(thermal) · 电池 \(battery) · 低电量 \(info.isLowPowerModeEnabled ? "开" : "关")\n"
            + "footprint \(footprint) / 可用 \(available) MiB"
    }

    // jit_describe can take compiler locks. Read once per snapshot, off main;
    // allowlist only typed state and aggregate counters, never module names.
    nonisolated private static func runtimeSummary() -> String {
        let report = ISHKernel.jitRuntimeStatusReport()
        let mode: String
        switch RuntimeJITCapability.LiveState.read(report, booted: true) {
        case .active(let region):
            mode = "JIT \(region.usedMB)/\(region.capacityMB) MB" + (region.isFull ? " (full)" : "")
        case .gadgets: mode = "gadgets"
        case .aotOnly: mode = "AOT only"
        case .pendingInitialization: mode = "pending"
        case .waiting, .unknown: mode = "NA"
        }
        let snapshot = AOJITShellStats.Snapshot(report: report)
        let aot = snapshot.aotOn ? "on" : (report.contains("\nAOT: off") ? "off" : "NA")
        let blocks = report.contains("blocks translated or looked up: ") ? String(snapshot.blocks) : "NA"
        let installs = report.contains("AOT installs: ") ? String(snapshot.installs) : "NA"
        let moved = report.contains("(moved: ") ? String(snapshot.moved) : "NA"
        return "模式 \(mode) · AOJIT \(aot)\n全局 blocks/installs/moved：\(blocks)/\(installs)/\(moved)"
    }

    func start(owner: AIChatViewModel, presenter: UIViewController) {
        Self.current = self
        self.owner = owner
        host = presenter
        before = resources()
        guard ISHKernel.shared.isBooted else { finish("跳过（iSH 未启动）"); return }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish(nil) }
        }
        deadline = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 25_000_000_000) } catch { return }
            self?.finish("达到 25 秒上限")
        }
        runStage()
    }

    private func runStage() {
        guard owner?.r22CheckEligible == true, let host, Self.presenter() === host else { finish(nil); return }
        guard ProcessInfo.processInfo.thermalState != .critical else { finish("跳过（热状态临界）"); return }
        guard ISHKernel.shared.isBooted else { finish("跳过（iSH 未启动）"); return }
        guard DispatchTime.now().uptimeNanoseconds - startTime.uptimeNanoseconds < 25_000_000_000 else {
            finish("达到 25 秒上限"); return
        }
        let index = stage
        stepDeadline = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 2_500_000_000) } catch { return }
            guard let self, self.stage == index else { return }
            // Don't pile new processes behind a stuck kernel/launch.
            if (0...7).contains(index) { self.results[index] = "超时" }
            self.finish("单项超时，余项跳过")
        }
        if index == -1 || index == 8 {
            Self.worker.async { [weak self] in
                guard self != nil else { return }
                let snapshot = R22LocalCheck.runtimeSummary()
                Task { @MainActor [weak self] in
                    guard let self, Self.current === self, self.stage == index else { return }
                    self.stepDeadline?.cancel()
                    self.runtime[index == -1 ? 0 : 1] = snapshot
                    if index == 8 { self.finish("结束"); return }
                    self.stage = 0
                    self.runStage()
                }
            }
            return
        }
        let job = Probe()
        probe = job
        Self.worker.async { [weak self] in
            guard self != nil else { return }
            let arguments: [String]
            let expected: String
            let code: Int32
            switch index {
            case 0...5:
                arguments = ["seq", "1", "4096"]
                expected = (1...4096).map { "\($0)\n" }.joined()
                code = 0
            case 6:
                arguments = ["printf", "中文\\r进度\\r\\n完成\\n"]
                expected = "中文\r进度\r\n完成\n"
                code = 0
            case 7:
                arguments = ["false"]
                expected = ""
                code = 1
            default: return
            }
            let began = DispatchTime.now().uptimeNanoseconds
            let pid = ISHShellExecutor.executeExecutable(
                "/bin/busybox", arguments: arguments, environment: [:],
                stdinData: nil, fsContext: 0, jobToken: job.token,
                lineCallback: nil, partialCallback: nil, completion: { [weak self] result in
                    let ok = result.exitCode == code && result.output.utf8.elementsEqual(expected.utf8)
                        && result.errorOutput.isEmpty
                    let ms = Double(DispatchTime.now().uptimeNanoseconds - began) / 1_000_000
                    // No guest output or diagnostic/error text is ever shown or retained.
                    Task { @MainActor [weak self] in
                        self?.record(index, duration: ok ? ms : nil, failure: "校验失败")
                    }
                })
            if pid < 0 {
                Task { @MainActor [weak self] in self?.record(index, duration: nil, failure: "启动失败") }
            }
        }
    }

    private func record(_ index: Int, duration: Double?, failure: String) {
        guard Self.current === self, stage == index else { return }
        stepDeadline?.cancel()
        probe = nil
        if let duration {
            results[index] = String(format: "%.2f", duration)
            if (1...5).contains(index) { milliseconds.append(duration) }
        } else {
            results[index] = failure
        }
        stage += 1
        runStage()
    }

    private func finish(_ result: String?) {
        guard Self.current === self else { return }
        Self.current = nil
        deadline?.cancel()
        stepDeadline?.cancel()
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
        probe?.stop()
        guard let result, owner?.r22CheckEligible == true, let host, Self.presenter() === host else { return }
        let after = resources()
        let elapsed = (DispatchTime.now().uptimeNanoseconds - startTime.uptimeNanoseconds) / 1_000_000
        let sorted = milliseconds.sorted()
        let stats = sorted.count == 5 ? String(format: "%.2f / %.2f", sorted[2], sorted[4]) : "NA"
        let report = ["R22 · iOS \(DeviceInfo.systemVersion) · \(result) · \(elapsed) ms",
                      "测试前\n\(before)\n\(runtime[0])",
                      "iSH seq 1…4096（19,373 字节，单位 ms）",
                      "预热：\(results[0])；成功 \(sorted.count)/5",
                      results[1...5].joined(separator: " / "),
                      "中位 / 最大：\(stats)",
                      "中文 CR/CRLF：\(results[6]) · 退出码 1：\(results[7])",
                      "测试后\n\(after)\n\(runtime[1])",
                      "数字表示校验通过的耗时；NA 代表未测或不可用。"].joined(separator: "\n")
        let alert = UIAlertController(title: "R22 本机自测", message: report, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "复制结果", style: .default) { _ in
            UIPasteboard.general.setItems([["public.utf8-plain-text": report]], options: [.localOnly: true])
        })
        alert.addAction(UIAlertAction(title: "关闭", style: .cancel))
        host.present(alert, animated: true)
    }
}
#endif
// END TEMP R22 CHECK

// MARK: - [T-turn-checkpoints] /undo

extension AIChatViewModel {
    func undoLastTurnFiles() {
        guard let sid = sessionId else {
            appendSystemInfo(AppLocalized("Nothing to undo: no file changes have been recorded in this conversation."),
                             icon: "arrow.uturn.backward")
            return
        }
        Task.detached(priority: .userInitiated) {
            let outcome = TurnCheckpointStore.undoLatest(sessionId: sid)
            await MainActor.run {
                guard let outcome else {
                    self.appendSystemInfo(AppLocalized("Nothing to undo: no file changes have been recorded in this conversation."),
                                          icon: "arrow.uturn.backward")
                    return
                }
                var text = AppLocalized("Undid the last turn's workspace changes (\(outcome.restored.count) file(s)).")
                if !outcome.restored.isEmpty {
                    text += "\n" + outcome.restored.prefix(20).map { "• " + $0 }.joined(separator: "\n")
                }
                if !outcome.failed.isEmpty {
                    text += "\n" + AppLocalized("Could not restore: \(outcome.failed.joined(separator: ", "))")
                }
                self.appendSystemInfo(text, icon: "arrow.uturn.backward")
            }
        }
    }
}
