import Foundation
import SwiftUI

// MARK: - Types

/// One approval decision for a command / action category.
///
/// [T-permission-v2] `followGlobal` and `askEveryTime` were added on top of the
/// original three levels. `followGlobal` (-1) is the "no explicit choice" state
/// used by the per-command privacy rows: storing it is the same as removing the
/// key, and it means the global approval mode decides. `askEveryTime` (3) is
/// appended, so every value a previous build wrote (0/1/2) keeps its meaning and
/// no migration is required.
enum OffloadPermissionLevel: Int, CaseIterable {
    case followGlobal = -1
    case bypass = 0
    case askOnce = 1
    case notAllowed = 2
    case askEveryTime = 3

    /// Wording used by the per-command privacy picker (unchanged from 1.x).
    var displayName: String {
        switch self {
        case .followGlobal: return AppLocalized("Follow Global")
        case .bypass: return AppLocalized("Always Allow")
        case .askOnce: return AppLocalized("Ask Once per Session")
        case .notAllowed: return AppLocalized("Never Allow")
        case .askEveryTime: return AppLocalized("Ask Every Time")
        }
    }

    /// How restrictive this level is, for picking the strictest of several
    /// commands contained in one shell line (`sh -c 'apple-photos … ; rm -rf /'`).
    var severity: Int {
        switch self {
        case .bypass: return 0
        case .askOnce: return 1
        case .askEveryTime: return 2
        case .notAllowed: return 3
        case .followGlobal: return -1
        }
    }

    static func strictest(_ levels: [OffloadPermissionLevel]) -> OffloadPermissionLevel? {
        levels.max(by: { $0.severity < $1.severity })
    }

    /// Declaration order is by raw value, but the pickers read better as
    /// follow → allow → ask once → ask every time → never.
    static var allCases: [OffloadPermissionLevel] {
        [.followGlobal, .bypass, .askOnce, .askEveryTime, .notAllowed]
    }
}

/// Global approval mode (Settings → Permissions → Approval Mode).
enum AgentPermissionMode: Int, CaseIterable, Identifiable {
    /// Risk based. Low runs, medium asks once per session, high asks every time.
    case auto = 0
    /// Everything above low asks every time.
    case manual = 1
    /// Never ask — except for `.blocked` risk, which can never be blanket-allowed.
    case allowAll = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .auto: return AppLocalized("Automatic")
        case .manual: return AppLocalized("Manual")
        case .allowAll: return AppLocalized("Allow All")
        }
    }

    var subtitle: String {
        switch self {
        case .auto: return AppLocalized("Risk-based; low-risk actions run immediately")
        case .manual: return AppLocalized("Ask every time except for low-risk actions")
        case .allowAll: return AppLocalized("Never ask")
        }
    }

    /// UserDefaults value under `agent.permission.mode` (same key as Android).
    static let storageKey = "agent.permission.mode"
}

/// What an action can do to the user's device or data.
enum ToolRisk: Int, Comparable, CaseIterable {
    case low = 0
    case medium = 1
    case high = 2
    /// Jailbreak-only capabilities (host system writes, injecting other
    /// processes). Never bypassed, not even by Allow All, and "Always Allow"
    /// is not offered for it.
    case blocked = 3

    static func < (lhs: ToolRisk, rhs: ToolRisk) -> Bool { lhs.rawValue < rhs.rawValue }

    var title: String {
        switch self {
        case .low: return AppLocalized("Low risk")
        case .medium: return AppLocalized("Medium risk")
        case .high: return AppLocalized("High risk")
        case .blocked: return AppLocalized("Blocked")
        }
    }

    /// Badge colours from the spec: grey / blue / orange / red.
    var badgeColor: Color {
        switch self {
        case .low: return .gray
        case .medium: return .blue
        case .high: return .orange
        case .blocked: return .red
        }
    }
}

/// A row in Settings → Permissions → Action Categories, and the unit a session
/// grant or a "始终允许此类" decision is remembered against.
enum PermissionCategory: String, CaseIterable, Identifiable {
    case shell = "shell"
    case fileWrite = "file_write"
    case browser = "browser"
    case subagent = "subagent"
    case memoryWrite = "memory_write"
    case applePrivacy = "apple_privacy"
    case hostFSRead = "host_fs_read"
    case hostFSWrite = "host_fs_write"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .shell: return AppLocalized("Shell Commands")
        case .fileWrite: return AppLocalized("File Writes")
        case .browser: return AppLocalized("Browser Actions")
        case .subagent: return AppLocalized("Sub Agents")
        case .memoryWrite: return AppLocalized("Memory Writes")
        case .applePrivacy: return AppLocalized("Privacy Data")
        case .hostFSRead: return AppLocalized("System File Reads (jailbreak)")
        case .hostFSWrite: return AppLocalized("System File Writes (jailbreak)")
        }
    }

    /// `agent.permission.override.<rawValue>` — identical to the Android keys so
    /// a synced setting lands on both platforms.
    var storageKey: String { "agent.permission.override.\(rawValue)" }

    /// Only offered on a jailbroken device.
    var isJailbreakOnly: Bool { self == .hostFSRead || self == .hostFSWrite }

    /// Absent override normally means "follow global". Host system writes are
    /// the exception: they default to "ask every time" so a stale build or a
    /// cleared preference can never silently widen them.
    var defaultOverride: OffloadPermissionLevel? {
        self == .hostFSWrite ? .askEveryTime : nil
    }
}

/// What the user tapped in the permission sheet.
enum PermissionResponse {
    case allowOnce
    case allowSession
    case alwaysAllow
    case deny
}

/// Why a shell command was escalated. Kept as data (not a formatted string) so
/// tests can assert the reason and the UI can localise it.
enum ShellRiskReason: String, CaseIterable {
    case recursiveDelete
    case pipeToShell
    case diskWrite
    case formatFilesystem
    case unsafePermissions
    case systemPathWrite
    case processControl
    case powerControl
    case rootExecution
    case configWrite
    case scheduledWork
    case crossSession
    case outsideSandbox
    case indirectExecution

    var title: String {
        switch self {
        case .recursiveDelete: return AppLocalized("Recursive delete")
        case .pipeToShell: return AppLocalized("Pipes a download into a shell")
        case .diskWrite: return AppLocalized("Raw disk write")
        case .formatFilesystem: return AppLocalized("Formats a filesystem")
        case .unsafePermissions: return AppLocalized("Makes files world-writable")
        case .systemPathWrite: return AppLocalized("Writes outside the sandbox")
        case .processControl: return AppLocalized("Kills processes")
        case .powerControl: return AppLocalized("Powers the device off or reboots it")
        case .rootExecution: return AppLocalized("Runs as root")
        case .configWrite: return AppLocalized("Changes app configuration")
        case .scheduledWork: return AppLocalized("Schedules work to run later")
        case .crossSession: return AppLocalized("Drives another chat session")
        case .outsideSandbox: return AppLocalized("Writes outside /var/minis")
        case .indirectExecution: return AppLocalized("Runs a command it cannot fully inspect")
        }
    }

    var risk: ToolRisk {
        switch self {
        case .systemPathWrite: return .blocked
        case .indirectExecution, .rootExecution: return .high
        default: return .high
        }
    }
}

// MARK: - Permission Request / Decision

enum PermissionResult {
    case allowed
    case denied(String)
}

struct PermissionRequest: Identifiable {
    let id: String
    let commandName: String
    let displayLabel: String
    let description: String
    /// The full shell command string, e.g. "apple-healthkit query --type steps"
    let fullCommand: String
    /// [T-permission-v2] Everything the sheet needs to explain the decision.
    let risk: ToolRisk
    let summary: String
    let details: [String]
    let category: PermissionCategory?
    /// Blocked risk and unknown tools do not offer "always allow".
    let allowsAlways: Bool
    let continuation: CheckedContinuation<PermissionResponse, Never>

    /// Parse the command arguments into displayable key-value pairs.
    /// Handles patterns like: `command subcommand --key value --flag`.
    ///
    /// Only the FIRST shell command's tokens are surfaced — anything past a
    /// pipe / chain operator (`&&`, `||`, `;`, `|`) or a redirect (`>`,
    /// `>>`, `<`) belongs to a separate process or is plumbing the user
    /// shouldn't have to skim through to grant a permission. Without this
    /// gate the previous parser dumped the redirect target, the chained
    /// `python3 -c "..."` blob, and every word inside the quoted python
    /// snippet as `arg` rows, pushing the Allow / Deny buttons below the
    /// sheet's bottom edge.
    /// [T-change-review] The diff lines of a file_edit / file_write preview
    /// (see `previewCommand`), nil for every other request.
    var changePreview: (title: String, lines: [String])? {
        guard fullCommand.hasPrefix("file_edit ") || fullCommand.hasPrefix("file_write (") else { return nil }
        let lines = fullCommand.components(separatedBy: "\n")
        guard lines.count > 1 else { return nil }
        return (lines[0], Array(lines.dropFirst()))
    }

    var parsedArguments: [(key: String, value: String)] {
        if changePreview != nil { return [] }
        let parts = Self.firstCommandTokens(fullCommand)
        guard parts.count > 1 else { return [] }

        var result: [(key: String, value: String)] = []
        // First non-command token is the subcommand
        var idx = 1
        if idx < parts.count && !parts[idx].hasPrefix("-") {
            result.append((key: "Action", value: parts[idx]))
            idx += 1
        }
        while idx < parts.count {
            let token = parts[idx]
            if token.hasPrefix("--") || token.hasPrefix("-") {
                let key = token.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                if idx + 1 < parts.count && !parts[idx + 1].hasPrefix("-") {
                    result.append((key: key, value: parts[idx + 1]))
                    idx += 2
                } else {
                    result.append((key: key, value: "true"))
                    idx += 1
                }
            } else {
                result.append((key: "arg", value: token))
                idx += 1
            }
        }
        return result
    }

    /// Whitespace-split the command but stop at the first shell separator so
    /// only the head command's tokens are returned. This is permissive about
    /// quoting (we don't try to honour `'...'` / `"..."` boundaries) — good
    /// enough for the permission-row preview where we just want to suppress
    /// the long tail past `&&`, redirects, etc. that confused users.
    private static let shellSeparators: Set<String> = [
        "&&", "||", ";", "|", ">", ">>", "<", "<<", "&",
    ]

    private static func firstCommandTokens(_ command: String) -> [String] {
        let raw = command.split(separator: " ").map(String.init)
        var head: [String] = []
        for token in raw {
            if shellSeparators.contains(token) { break }
            head.append(token)
        }
        return head
    }
}

/// Result of evaluating one tool call against the permission policy.
struct PermissionDecision {
    let allowed: Bool
    /// Model-facing explanation when denied (empty when allowed).
    let message: String
    /// Short line for the tool card.
    let uiMessage: String
    let risk: ToolRisk
    let category: PermissionCategory?

    static func allow(risk: ToolRisk, category: PermissionCategory?) -> PermissionDecision {
        PermissionDecision(allowed: true, message: "", uiMessage: "", risk: risk, category: category)
    }
}

/// Everything the policy needs to know about WHERE a call is running. Kept
/// separate from the tool arguments so tests can drive the matrix directly.
struct PermissionRunContext {
    /// Session bucket for "ask once per session" grants. For a sub agent this is
    /// the PARENT session id, so it inherits what the user already approved.
    let sessionId: String
    /// True for a `subagent_task` child run.
    let isSubAgent: Bool
    /// False for anything the user cannot answer right now: a programmatic
    /// prompt (scheduled job, Shortcut, CLI), a background run, or a sub agent.
    let canReachUser: Bool

    static func interactive(sessionId: String?) -> PermissionRunContext {
        PermissionRunContext(sessionId: normalizedSessionId(sessionId),
                             isSubAgent: false,
                             canReachUser: true)
    }

    static func normalizedSessionId(_ sessionId: String?) -> String {
        let trimmed = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? OFFLOAD_GLOBAL_SESSION_ID : trimmed
    }
}

// MARK: - Command Definitions

enum OffloadCommandCategory: String, CaseIterable {
    case privacy = "Privacy"
    case media = "Media"
    case system = "System"
}

struct OffloadCommandInfo {
    let name: String
    let displayLabel: String
    let description: String
    let category: OffloadCommandCategory
    /// Only privacy-sensitive commands appear in Settings
    let showInSettings: Bool
}

// MARK: - Risk classification

/// One classified tool call: what it can touch, how risky that is, and the
/// concrete evidence shown in the prompt.
struct ToolCallClassification {
    let risk: ToolRisk
    let category: PermissionCategory?
    let summary: String
    let details: [String]
    /// Registered `apple-*` commands found anywhere in the invocation. Their
    /// legacy per-command level still wins over the category/global policy.
    let legacyCommands: [String]
    /// Tools that must never be gated (the model asking the user a question).
    let isExempt: Bool
    /// True when the risk came from something OTHER than the privacy command
    /// itself (dangerous shell pattern, opaque script, write outside the
    /// sandbox). A per-command "Always Allow" must not cover that part.
    var hasNonPrivacyRisk: Bool = false

    static func exempt() -> ToolCallClassification {
        ToolCallClassification(risk: .low, category: nil, summary: "", details: [],
                               legacyCommands: [], isExempt: true)
    }
}

/// Maps a tool name + arguments onto a risk level and an action category.
///
/// This runs BEFORE execution in `AIChatViewModel+ConcurrentTools`, and it is
/// deliberately conservative: anything it cannot fully inspect is `high`, never
/// "not a recognised command, run it unchecked".
enum ToolRiskClassifier {

    /// Read-only browser actions. Everything not listed here and not in
    /// `browserHighActions` is treated as a medium-risk interaction.
    static let browserLowActions: Set<String> = [
        "get_text", "screenshot", "list_tabs", "wait_for_dom_stable",
        "get_page_info", "get_backbone", "get_readable",
    ]

    /// Actions that can read credentials or run arbitrary code in the page.
    static let browserHighActions: Set<String> = [
        "execute_js", "get_cookies", "set_cookies", "fetch",
    ]

    /// Commands that expose personal data (spec §5.3 high risk).
    static let highRiskOffloadCommands: Set<String> = [
        "apple-healthkit", "apple-calendar", "apple-reminders", "apple-photos",
        "apple-location", "apple-homekit", "apple-clipboard",
    ]

    static func classify(toolName: String, args: [String: Any]) -> ToolCallClassification {
        let name = toolName.lowercased()

        switch name {
        case "user_ask":
            // The agent asking the user something is the opposite of a
            // privileged action — gating it would deadlock every clarification.
            return .exempt()

        case "shell_execute":
            return classifyShell(args)

        case "file_write", "file_edit":
            let path = firstString(args, keys: ["path", "file_path", "filename"]) ?? ""
            let bytes = (args["content"] as? String)?.utf8.count
                ?? (args["new_string"] as? String)?.utf8.count ?? 0
            let risk: ToolRisk = isSandboxPath(path) ? .medium : .high
            var details: [String] = []
            if !path.isEmpty { details.append(path) }
            if risk == .high { details.append(ShellRiskReason.outsideSandbox.title) }
            let size = bytes > 0 ? ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) : ""
            let summary = [name, size, path].filter { !$0.isEmpty }.joined(separator: " ")
            return ToolCallClassification(risk: risk, category: .fileWrite,
                                          summary: summary, details: details,
                                          legacyCommands: [], isExempt: false)

        case "file_read", "read_image", "memory_get", "load_tool_docs", "todo_write", "search_files":
            return ToolCallClassification(risk: .low, category: nil,
                                          summary: name, details: [],
                                          legacyCommands: [], isExempt: false)

        case "memory_write":
            let key = (args["path"] as? String) ?? (args["file"] as? String) ?? ""
            return ToolCallClassification(risk: .medium, category: .memoryWrite,
                                          summary: key.isEmpty ? name : "\(name) \(key)",
                                          details: [], legacyCommands: [], isExempt: false)

        case "browser_use":
            let action = ((args["action"] as? String) ?? "navigate").lowercased()
            let risk: ToolRisk
            if browserHighActions.contains(action) {
                risk = .high
            } else if browserLowActions.contains(action) {
                risk = .low
            } else {
                risk = .medium
            }
            let url = (args["url"] as? String) ?? ""
            var details: [String] = []
            if !url.isEmpty { details.append(url) }
            if action == "execute_js", let js = args["script"] as? String {
                details.append(String(js.prefix(160)))
            }
            return ToolCallClassification(risk: risk, category: .browser,
                                          summary: "browser_use \(action)", details: details,
                                          legacyCommands: [], isExempt: false)

        case "subagent_task":
            let action = ((args["action"] as? String) ?? "delegate").lowercased()
            // Inspecting or steering what this conversation already started is
            // not a new privilege; starting work is.
            let lowRisk = ["status", "steer", "cancel"].contains(action)
            let agent = (args["agent"] as? String) ?? ""
            let task = (args["task"] as? String) ?? ""
            var details: [String] = []
            if !agent.isEmpty { details.append(agent) }
            if !task.isEmpty { details.append(String(task.prefix(160))) }
            return ToolCallClassification(risk: lowRisk ? .low : .high, category: .subagent,
                                          summary: "subagent_task \(action) \(agent)".trimmingCharacters(in: .whitespaces),
                                          details: details, legacyCommands: [], isExempt: false)

        default:
            if name.hasPrefix("host_fs.") || name.hasPrefix("hostfs.") {
                return classifyHostFS(name: name, args: args)
            }
            // Unknown tool (MCP server, future built-in): we cannot say what it
            // will do, so it is high risk and asks every time. Better a prompt
            // than an unaudited capability.
            return ToolCallClassification(risk: .high, category: nil,
                                          summary: name, details: [],
                                          legacyCommands: [], isExempt: false)
        }
    }

    // MARK: - Shell

    private static func classifyShell(_ args: [String: Any]) -> ToolCallClassification {
        let command = (args["command"] as? String) ?? ""
        let analysis = ShellCommandAnalyzer.analyze(command)

        var risk: ToolRisk = .medium
        var category: PermissionCategory = .shell
        for reason in analysis.reasons {
            risk = max(risk, reason.risk)
        }
        if analysis.uncertain {
            risk = max(risk, .high)
        }

        let found = analysis.offloadCommands
        let privacy = found.filter { highRiskOffloadCommands.contains($0) }
        if !privacy.isEmpty {
            risk = max(risk, .high)
            category = .applePrivacy
        } else if !found.isEmpty && analysis.reasons.isEmpty && !analysis.uncertain {
            // Non-privacy Apple commands (weather, maps, device, …) carry no
            // personal data: the spec puts them at low risk.
            risk = .low
        }

        var details: [String] = []
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { details.append(String(trimmed.prefix(160))) }
        for reason in analysis.reasons { details.append(reason.title) }
        if analysis.uncertain { details.append(ShellRiskReason.indirectExecution.title) }

        return ToolCallClassification(risk: risk, category: category,
                                      summary: trimmed.isEmpty ? "shell_execute" : String(trimmed.prefix(120)),
                                      details: details,
                                      legacyCommands: found,
                                      isExempt: false,
                                      hasNonPrivacyRisk: !analysis.reasons.isEmpty || analysis.uncertain)
    }

    // MARK: - Host filesystem (jailbreak)

    private static func classifyHostFS(name: String, args: [String: Any]) -> ToolCallClassification {
        let path = firstString(args, keys: ["path", "file_path"]) ?? ""
        var risk: ToolRisk = .medium
        var category: PermissionCategory = .hostFSRead
        if name.contains("system") {
            risk = .blocked
            category = .hostFSWrite
        } else if name.contains("write") {
            risk = .high
            category = .hostFSWrite
        }
        var details: [String] = []
        if !path.isEmpty { details.append(path) }
        return ToolCallClassification(risk: risk, category: category,
                                      summary: path.isEmpty ? name : "\(name) \(path)",
                                      details: details, legacyCommands: [], isExempt: false)
    }

    // MARK: - Helpers

    /// `/var/minis/**`, `/tmp`, and the app's own container are the sandbox the
    /// agent is expected to write in. Anything else is high risk.
    static func isSandboxPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return true }
        let p: String
        if path.hasPrefix("minis://") {
            p = "/var/minis/" + String(path.dropFirst("minis://".count))
        } else {
            p = path
        }
        let allowedPrefixes = [
            "/var/minis", "/tmp/", "/private/tmp", "/var/tmp",
            "/var/mobile/Documents", "/var/mobile/Library/Minis",
        ]
        if p == "/var/minis" { return true }
        return allowedPrefixes.contains { p == $0 || p.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
    }

    private static func firstString(_ args: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let v = args[key] as? String, !v.isEmpty { return v }
        }
        return nil
    }
}

// MARK: - Shell command analysis

/// Two-stage shell analysis (spec §5.7-2):
///
///  1. **command extraction** — unwrap `sh -c`, `env`, `sudo`, `nohup`,
///     `xargs`, `eval`, `timeout`, command substitution and pipes, up to three
///     levels deep, so `sh -c 'apple-healthkit …'` is seen for what it is;
///  2. **dangerous pattern matching** over the whole line.
///
/// Anything it cannot resolve sets `uncertain`, which the classifier turns into
/// HIGH — never into a silent pass.
enum ShellCommandAnalyzer {

    struct Analysis {
        var commands: [String] = []
        var offloadCommands: [String] = []
        var reasons: [ShellRiskReason] = []
        var uncertain = false
        /// Set when a `minis-config` call uses a mutating verb.
        var configWrite = false

        var seesAnything: Bool { !commands.isEmpty }
    }

    // MARK: Public

    static func analyze(_ command: String) -> Analysis {
        var analysis = Analysis()
        var visited = Set<String>()
        expand(command, depth: 0, analysis: &analysis, visited: &visited)
        scanDangerPatterns(command, analysis: &analysis)
        annotateCommands(&analysis)
        return analysis
    }

    // MARK: Expansion

    private static let shellNames: Set<String> = ["sh", "bash", "zsh", "dash", "ash", "ksh", "fish", "csh", "tcsh"]
    private static let wrapperNames: Set<String> = [
        "env", "nohup", "exec", "command", "builtin", "time", "nice", "ionice",
        "stdbuf", "caffeinate", "sudo", "doas", "xargs", "timeout", "watch", "setsid",
    ]

    private static func expand(_ raw: String, depth: Int, analysis: inout Analysis, visited: inout Set<String>) {
        guard depth <= 3 else {
            analysis.uncertain = true
            return
        }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !visited.contains(key) else { return }
        visited.insert(key)

        for segment in segments(key) {
            var tokens = tokenize(segment)
            var guardCount = 0
            var handled = false

            while !tokens.isEmpty, guardCount < 5 {
                guardCount += 1
                // Leading VAR=value assignments.
                while let first = tokens.first, isAssignment(first) {
                    tokens.removeFirst()
                }
                guard let first = tokens.first else { break }
                let base = basename(stripQuotes(first))

                if shellNames.contains(base) {
                    if let idx = shellFlagCIndex(tokens) {
                        let rest = tokens.dropFirst(idx + 1)
                        let script = rest.joined(separator: " ")
                        if script.isEmpty {
                            analysis.uncertain = true
                        } else {
                            expand(script, depth: depth + 1, analysis: &analysis, visited: &visited)
                        }
                    } else if tokens.count > 1 {
                        // `sh script.sh` — the script body is not visible here.
                        analysis.uncertain = true
                        record(base, tokens: Array(tokens.dropFirst()), analysis: &analysis)
                    }
                    handled = true
                    break
                }

                if base == "eval" {
                    let script = tokens.dropFirst().joined(separator: " ")
                    if script.isEmpty {
                        analysis.uncertain = true
                    } else {
                        expand(script, depth: depth + 1, analysis: &analysis, visited: &visited)
                    }
                    handled = true
                    break
                }

                if wrapperNames.contains(base) {
                    var rest = Array(tokens.dropFirst())
                    // Drop the wrapper's own flags and numeric arguments.
                    while let candidate = rest.first,
                          candidate.hasPrefix("-") || Int(candidate) != nil {
                        rest.removeFirst()
                    }
                    if base == "sudo" || base == "doas" {
                        addReason(.rootExecution, to: &analysis)
                    }
                    if rest.isEmpty {
                        break
                    }
                    tokens = rest
                    continue
                }

                record(base, tokens: Array(tokens.dropFirst()), analysis: &analysis)
                break
            }

            if !handled, tokens.isEmpty { continue }
        }
    }

    private static func shellFlagCIndex(_ tokens: [String]) -> Int? {
        for (i, t) in tokens.enumerated().dropFirst() {
            if t == "-c" || t == "--command" { return i }
            if t.hasPrefix("-") && !t.hasPrefix("--") && t.dropFirst().contains("c") { return i }
        }
        return nil
    }

    private static func record(_ rawName: String, tokens: [String] = [], analysis: inout Analysis) {
        let name = basename(stripQuotes(rawName))
        guard !name.isEmpty else { return }
        if name.hasPrefix("$") || name.contains("$(") {
            analysis.uncertain = true
            return
        }
        if !analysis.commands.contains(name) {
            analysis.commands.append(name)
        }
        if OffloadCommandRegistry.allCommands.contains(where: { $0.name == name }),
           !analysis.offloadCommands.contains(name) {
            analysis.offloadCommands.append(name)
        }
        if name == "minis-config" || name == "minis_config" {
            let verb = tokens.first?.lowercased() ?? ""
            let readOnlyVerbs: Set<String> = ["get", "list", "help", "topic-help", "schema",
                                              "paths", "export", "search", "describe"]
            if !verb.isEmpty && !readOnlyVerbs.contains(verb) {
                analysis.configWrite = true
            }
        }
    }

    // MARK: Command-level annotation

    private static func annotateCommands(_ analysis: inout Analysis) {
        if analysis.configWrite {
            addReason(.configWrite, to: &analysis)
        }
        for command in analysis.commands {
            switch command {
            case "minis-scheduled":
                addReason(.scheduledWork, to: &analysis)
            case "minis-sessions-cli":
                addReason(.crossSession, to: &analysis)
            case "minis-device":
                // [T-linux-device-bridge] Its argument is a whole device shell
                // command line, which this analysis does not look inside.
                addReason(.indirectExecution, to: &analysis)
            default:
                break
            }
        }
        if !analysis.commands.isEmpty && analysis.commands.allSatisfy({ $0.hasPrefix("$") }) {
            analysis.uncertain = true
        }
    }

    // MARK: Danger patterns

    private struct Pattern {
        let regex: NSRegularExpression
        let reason: ShellRiskReason
    }

    private static let patterns: [Pattern] = {
        func p(_ pattern: String, _ reason: ShellRiskReason) -> Pattern? {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
            return Pattern(regex: re, reason: reason)
        }
        return [
            p(#"\brm\s+(?:-[A-Za-z]*[rR][A-Za-z]*|--recursive)"#, .recursiveDelete),
            p(#"\b(?:curl|wget)\b[^|;]*\|\s*(?:sudo\s+)?(?:ba|z|da|a|k)?sh\b"#, .pipeToShell),
            p(#"\bdd\s+[^|;]*(?:of=|if=)"#, .diskWrite),
            p(#"\bmkfs(?:\.[A-Za-z0-9]+)?\b|\bnewfs\b"#, .formatFilesystem),
            p(#"\bchmod\s+(?:-[A-Za-z]+\s+)*(?:777|a\+rwx)\s+/"#, .unsafePermissions),
            p(#"\bchown\s+-[A-Za-z]*R"#, .unsafePermissions),
            p(#"\b(?:launchctl|nvram|csrutil)\b|>\s*/(?:System|private/var|Library/LaunchDaemons|bin|sbin|usr)/"#, .systemPathWrite),
            p(#"\b(?:killall|pkill)\b|\bkill\s+-9\s+1\b"#, .processControl),
            p(#"\b(?:shutdown|reboot|halt)\b"#, .powerControl),
            p(#"\bmount\s+-[A-Za-z]*o\s+rw\b"#, .systemPathWrite),
            p(#":\s*\(\s*\)\s*\{"#, .indirectExecution),
        ].compactMap { $0 }
    }()

    private static let sandboxWriteTargets = ["/var/minis", "/tmp", "/private/tmp", "/var/tmp", "/dev/null",
                                              "/dev/stdout", "/dev/stderr", "/dev/fd/"]

    private static func scanDangerPatterns(_ command: String, analysis: inout Analysis) {
        let range = NSRange(location: 0, length: (command as NSString).length)
        for pattern in patterns where pattern.regex.firstMatch(in: command, options: [], range: range) != nil {
            addReason(pattern.reason, to: &analysis)
        }

        // Writes to absolute paths outside the sandbox: `> /etc/x`, `>> /etc/x`,
        // `tee /etc/x`. Redirections to /dev/null and friends are ignored.
        for target in redirectTargets(command) {
            let path = target.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            guard path.hasPrefix("/") else { continue }
            let allowed = sandboxWriteTargets.contains { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
            if !allowed {
                addReason(.outsideSandbox, to: &analysis)
            }
        }

        // A command that produced no tokens at all is not something we can
        // reason about (e.g. a bare `$(...)`).
        if analysis.commands.isEmpty && !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            analysis.uncertain = true
        }
    }

    private static func redirectTargets(_ command: String) -> [String] {
        var out: [String] = []
        let ns = command as NSString
        let re = try? NSRegularExpression(pattern: #"(?:^|\s)(?:>>?|\btee\s+(?:-a\s+)?)\s*("[^"]+"|'[^']+'|[^\s;|&]+)"#)
        re?.enumerateMatches(in: command, options: [], range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            guard let match, match.numberOfRanges > 1 else { return }
            out.append(ns.substring(with: match.range(at: 1)))
        }
        return out
    }

    private static func addReason(_ reason: ShellRiskReason, to analysis: inout Analysis) {
        if !analysis.reasons.contains(reason) {
            analysis.reasons.append(reason)
        }
    }

    // MARK: Tokenisation

    /// Split a command line into simple commands on `;`, newlines, `&&`, `||`,
    /// `|` and lone `&`, while honouring quotes. Command substitutions
    /// (`$(…)`, backticks) are expanded recursively by the caller through
    /// `segments` returning their bodies as extra segments.
    static func segments(_ line: String) -> [String] {
        var out: [String] = []
        var current = ""
        var quote: Character?
        var i = line.startIndex

        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { out.append(trimmed) }
            current = ""
        }

        while i < line.endIndex {
            let ch = line[i]
            if let q = quote {
                current.append(ch)
                if ch == "\\" {
                    let next = line.index(after: i)
                    if next < line.endIndex { current.append(line[next]); i = next }
                } else if ch == q {
                    quote = nil
                }
                i = line.index(after: i)
                continue
            }
            switch ch {
            case "'", "\"":
                quote = ch
                current.append(ch)
                i = line.index(after: i)
            case "\\":
                current.append(ch)
                let next = line.index(after: i)
                if next < line.endIndex { current.append(line[next]); i = next }
                i = line.index(after: i)
            case "`":
                if let end = line[line.index(after: i)...].firstIndex(of: "`") {
                    let inner = String(line[line.index(after: i)..<end])
                    out.append(contentsOf: segments(inner))
                    i = line.index(after: end)
                } else {
                    current.append(ch)
                    i = line.index(after: i)
                }
            case "$":
                let next = line.index(after: i)
                if next < line.endIndex, line[next] == "(" {
                    var depthCount = 1
                    var j = line.index(after: next)
                    var inner = ""
                    while j < line.endIndex, depthCount > 0 {
                        let c = line[j]
                        if c == "(" { depthCount += 1 }
                        if c == ")" { depthCount -= 1; if depthCount == 0 { break } }
                        inner.append(c)
                        j = line.index(after: j)
                    }
                    out.append(contentsOf: segments(inner))
                    i = j < line.endIndex ? line.index(after: j) : line.endIndex
                } else {
                    current.append(ch)
                    i = line.index(after: i)
                }
            case ";", "\n":
                flush()
                i = line.index(after: i)
            case "&":
                let next = line.index(after: i)
                if next < line.endIndex, line[next] == "&" {
                    flush()
                    i = line.index(after: next)
                } else if current.hasSuffix(">") || current.hasSuffix("<") {
                    // `2>&1` and friends: part of the redirect, not a separator.
                    current.append(ch)
                    i = line.index(after: i)
                } else {
                    flush()
                    i = line.index(after: i)
                }
            case "|":
                let next = line.index(after: i)
                if next < line.endIndex, line[next] == "|" {
                    flush()
                    i = line.index(after: next)
                } else {
                    flush()
                    i = line.index(after: i)
                }
            default:
                current.append(ch)
                i = line.index(after: i)
            }
        }
        flush()
        return out
    }

    static func tokenize(_ segment: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var hasContent = false
        var i = segment.startIndex

        while i < segment.endIndex {
            let ch = segment[i]
            if let q = quote {
                if ch == q {
                    quote = nil
                } else if ch == "\\", q == "\"" {
                    let next = segment.index(after: i)
                    if next < segment.endIndex { current.append(segment[next]); i = next }
                } else {
                    current.append(ch)
                }
                i = segment.index(after: i)
                continue
            }
            switch ch {
            case "'", "\"":
                quote = ch
                hasContent = true
            case " ", "\t":
                if hasContent || !current.isEmpty {
                    tokens.append(current)
                    current = ""
                    hasContent = false
                }
            case "\\":
                let next = segment.index(after: i)
                if next < segment.endIndex { current.append(segment[next]); i = next }
                hasContent = true
            default:
                current.append(ch)
                hasContent = true
            }
            i = segment.index(after: i)
        }
        if hasContent || !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func stripQuotes(_ s: String) -> String {
        s.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }

    private static func basename(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    private static func isAssignment(_ token: String) -> Bool {
        guard let eq = token.firstIndex(of: "=") else { return false }
        let name = token[token.startIndex..<eq]
        return !name.isEmpty && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }
}

// MARK: - Manager

/// Fallback session id used when a permission check has no chat session
/// context (e.g. invocations outside the chat flow, or before a session id has
/// been assigned). Mirrors the Android constant `OFFLOAD_GLOBAL_SESSION_ID`
/// (commit 20d8e68) so per-session grants stay wire-compatible across platforms.
let OFFLOAD_GLOBAL_SESSION_ID = "offload-global"

/// Non-isolated command registry: the shell analyser and the classifier run off
/// the main actor, so the list cannot live on the @MainActor manager (accessing
/// a MainActor-isolated static from a nonisolated context is a compile error).
enum OffloadCommandRegistry {
    static let allCommands: [OffloadCommandInfo] = [
        // Privacy — user-configurable
        .init(name: "apple-healthkit", displayLabel: AppLocalized("HealthKit"), description: AppLocalized("Steps, heart rate, sleep, and other health records"), category: .privacy, showInSettings: true),
        .init(name: "apple-calendar", displayLabel: AppLocalized("Calendar"), description: AppLocalized("Events, schedules, and calendar details"), category: .privacy, showInSettings: true),
        .init(name: "apple-reminders", displayLabel: AppLocalized("Reminders"), description: AppLocalized("Tasks, due dates, and reminder lists"), category: .privacy, showInSettings: true),
        .init(name: "apple-photos", displayLabel: AppLocalized("Photos"), description: AppLocalized("Photos, videos, and album metadata"), category: .privacy, showInSettings: true),
        .init(name: "apple-location", displayLabel: AppLocalized("Location"), description: AppLocalized("Current GPS coordinates and location history"), category: .privacy, showInSettings: true),
        .init(name: "apple-homekit", displayLabel: AppLocalized("HomeKit"), description: AppLocalized("Smart home devices, rooms, and scenes"), category: .privacy, showInSettings: true),
        .init(name: "apple-clipboard", displayLabel: AppLocalized("Clipboard"), description: AppLocalized("Text and images copied to the clipboard"), category: .privacy, showInSettings: true),
        // Media — no personal data, always bypass
        .init(name: "apple-speak", displayLabel: "Speak", description: "", category: .media, showInSettings: false),
        .init(name: "apple-speech", displayLabel: "Speech", description: "", category: .media, showInSettings: false),
        .init(name: "apple-player", displayLabel: "Player", description: "", category: .media, showInSettings: false),
        .init(name: "apple-media", displayLabel: "Media", description: "", category: .media, showInSettings: false),
        // System — no personal data, always bypass
        .init(name: "apple-device", displayLabel: "Device", description: "", category: .system, showInSettings: false),
        // [T-linux-device-bridge] Runs a command line on the device itself.
        .init(name: "minis-device", displayLabel: "Device Shell", description: "", category: .system, showInSettings: false),
        .init(name: "apple-notification", displayLabel: "Notification", description: "", category: .system, showInSettings: false),
        .init(name: "apple-alarm", displayLabel: "Alarm", description: "", category: .system, showInSettings: false),
        .init(name: "apple-open", displayLabel: "Open URL", description: "", category: .system, showInSettings: false),
        .init(name: "apple-maps", displayLabel: "Maps", description: "", category: .system, showInSettings: false),
        .init(name: "apple-weather", displayLabel: "Weather", description: "", category: .system, showInSettings: false),
        .init(name: "apple-nlp", displayLabel: "NLP", description: "", category: .system, showInSettings: false),
        .init(name: "apple-vision", displayLabel: "Vision", description: "", category: .system, showInSettings: false),
    ]
}

@MainActor
final class OffloadPermissionManager: ObservableObject {
    static let shared = OffloadPermissionManager()

    /// Registry lives outside the actor (see `OffloadCommandRegistry`).
    static let allCommands = OffloadCommandRegistry.allCommands

    @Published var pendingRequest: PermissionRequest?
    @Published private(set) var mode: AgentPermissionMode

    /// Per-session grants: [sessionId: Set<"cmd:apple-photos" | "cat:shell">].
    /// A sub agent is keyed by its PARENT session so it inherits approvals.
    private var sessionGrants: [String: Set<String>] = [:]
    /// Prompts are serialised: two parallel medium/high tool calls must not
    /// fight over the single sheet (the loser's continuation would leak).
    private let promptSlots = PromptSlotQueue()
    private var promptTimeoutTask: Task<Void, Never>?

    private let defaults = UserDefaults.standard
    private let logger = AppLogger(category: "AgentPermission")

    private init() {
        if let raw = UserDefaults.standard.object(forKey: AgentPermissionMode.storageKey) as? Int,
           let stored = AgentPermissionMode(rawValue: raw) {
            self.mode = stored
        } else {
            // [T-permission-v2 migration] A fresh install starts at Automatic.
            // A user who had pressed the old "Set All Bypass" (every privacy
            // command stored as bypass) keeps that habit as Allow All — but only
            // when at least one key exists, otherwise "all bypass" is vacuously
            // true and every new user would silently get Allow All.
            let storedLevels = Self.allCommands.compactMap { info -> OffloadPermissionLevel? in
                guard let raw = UserDefaults.standard.object(forKey: "offloadPermission.\(info.name)") as? Int,
                      let level = OffloadPermissionLevel(rawValue: raw) else { return nil }
                return level
            }
            let wasAllBypass = !storedLevels.isEmpty && storedLevels.allSatisfy { $0 == .bypass }
            self.mode = wasAllBypass ? .allowAll : .auto
            UserDefaults.standard.set(self.mode.rawValue, forKey: AgentPermissionMode.storageKey)
        }
    }

    // MARK: - Legacy first-token extractor

    /// The offload command a shell invocation names as its FIRST token, or nil.
    ///
    /// This is the 1.x matcher, kept because the kernel dispatches on the
    /// basename of argv[0] (deps/ish/kernel/native_offload.c) and because
    /// `OffloadPermissionBypassTests` pins that contract. It is **not** the
    /// gate any more: `ShellCommandAnalyzer` unwraps `sh -c`, `env`, pipes and
    /// `$()`, and `ToolRiskClassifier` treats anything it cannot resolve as
    /// high risk. Keeping the old helper (and its documented blind spot) makes
    /// the improvement measurable instead of silently swapping the rule.
    nonisolated static func extractOffloadCommand(from shellCommand: String) -> String? {
        let trimmed = shellCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstToken = trimmed.split(separator: " ", maxSplits: 1).first.map(String.init) ?? trimmed
        let basename = (firstToken as NSString).lastPathComponent
        if OffloadCommandRegistry.allCommands.contains(where: { $0.name == basename }) {
            return basename
        }
        return nil
    }

    // MARK: - Storage: global mode

    func setMode(_ newMode: AgentPermissionMode) {
        guard newMode != mode else { return }
        mode = newMode
        defaults.set(newMode.rawValue, forKey: AgentPermissionMode.storageKey)
        // A mode switch resets in-flight session grants: they were issued under
        // the old policy and must not silently outlive it.
        sessionGrants.removeAll()
        logger.info("Approval mode → \(newMode.rawValue)")
    }

    /// Toolbar action. Allow All, but the blocked-level categories are pinned to
    /// Ask Every Time — "never ask" must not cover host system writes or root.
    func allowAllActions() {
        for category in PermissionCategory.allCases {
            setOverride(category == .hostFSWrite ? .askEveryTime : nil, for: category)
        }
        setMode(.allowAll)
    }

    /// Kept for callers/tests written against 1.x.
    func setAllBypass() {
        for cmd in Self.allCommands {
            setPermissionLevel(.bypass, for: cmd.name)
        }
        allowAllActions()
    }

    // MARK: - Storage: per-command (privacy) levels

    private func defaultsKey(for command: String) -> String {
        "offloadPermission.\(command)"
    }

    /// The level a user explicitly chose for a privacy command, or nil when the
    /// row is on "Follow Global" (including never touched).
    func storedPermissionLevel(for command: String) -> OffloadPermissionLevel? {
        guard let raw = defaults.object(forKey: defaultsKey(for: command)) as? Int,
              let level = OffloadPermissionLevel(rawValue: raw),
              level != .followGlobal else { return nil }
        return level
    }

    /// What the privacy picker shows. `.followGlobal` when there is no explicit
    /// choice — the Settings UI renders it as "Follow Global" rather than
    /// pretending the command is bypassed.
    func permissionLevel(for command: String) -> OffloadPermissionLevel {
        storedPermissionLevel(for: command) ?? .followGlobal
    }

    func setPermissionLevel(_ level: OffloadPermissionLevel, for command: String) {
        if level == .followGlobal {
            defaults.removeObject(forKey: defaultsKey(for: command))
        } else {
            defaults.set(level.rawValue, forKey: defaultsKey(for: command))
        }
        sessionGrants.removeAll()
    }

    // MARK: - Storage: category overrides

    /// Raw stored override, `.followGlobal` when unset.
    func overrideLevel(for category: PermissionCategory) -> OffloadPermissionLevel {
        guard let raw = defaults.object(forKey: category.storageKey) as? Int,
              let level = OffloadPermissionLevel(rawValue: raw) else {
            return .followGlobal
        }
        return level
    }

    /// The override that should actually be applied: stored value, else the
    /// category's own default (host system writes default to Ask Every Time).
    func effectiveOverride(for category: PermissionCategory) -> OffloadPermissionLevel? {
        let stored = overrideLevel(for: category)
        if stored != .followGlobal { return stored }
        return category.defaultOverride
    }

    func setOverride(_ level: OffloadPermissionLevel?, for category: PermissionCategory) {
        guard let level, level != .followGlobal else {
            defaults.removeObject(forKey: category.storageKey)
            sessionGrants.removeAll()
            return
        }
        defaults.set(level.rawValue, forKey: category.storageKey)
        sessionGrants.removeAll()
    }

    // MARK: - Policy (pure)

    /// The 3×4 matrix from spec §5.8. Pure and static so the matrix test can
    /// call it without touching UserDefaults or the UI.
    nonisolated static func policyLevel(mode: AgentPermissionMode, risk: ToolRisk) -> OffloadPermissionLevel {
        switch (mode, risk) {
        case (.allowAll, .blocked): return .askEveryTime
        case (.allowAll, _):        return .bypass
        case (.auto, .low):         return .bypass
        case (.auto, .medium):      return .askOnce
        case (.auto, .high):        return .askEveryTime
        case (.auto, .blocked):     return .askEveryTime
        case (.manual, .low):       return .bypass
        case (.manual, _):          return .askEveryTime
        }
    }

    // MARK: - Evaluate (single entry point for the dispatch site)

    /// Classify + decide in one call. Never throws; a denial is a decision.
    func evaluate(toolName: String,
                  args: [String: Any],
                  context: PermissionRunContext) async -> (decision: PermissionDecision, classification: ToolCallClassification) {
        let classification = ToolRiskClassifier.classify(toolName: toolName, args: args)
        guard !classification.isExempt else {
            return (.allow(risk: classification.risk, category: classification.category), classification)
        }
        let decision = await decide(classification: classification,
                                    toolName: toolName,
                                    args: args,
                                    context: context)
        return (decision, classification)
    }

    func decide(classification: ToolCallClassification,
                toolName: String,
                args: [String: Any],
                context: PermissionRunContext) async -> PermissionDecision {
        let risk = classification.risk
        let category = classification.category
        let sessionKey = PermissionRunContext.normalizedSessionId(context.sessionId)
        let display = displayInfo(toolName: toolName, classification: classification)
        let fullCommand = previewCommand(toolName: toolName, args: args, classification: classification)

        // 1) Blocked is never bypassed — not by Allow All, not by an override,
        //    not by "always allow". It can only be approved per call.
        if risk == .blocked {
            guard context.canReachUser else {
                return denied(unattendedMessage(display.label), risk: risk, category: category)
            }
            guard await promptSlots.acquire() else {
                return denied(declinedMessage(display.label), risk: risk, category: category)
            }
            let response = await requestApproval(
                risk: risk, category: category, displayLabel: display.label,
                description: display.description, summary: classification.summary,
                details: classification.details, fullCommand: fullCommand,
                allowsAlways: false)
            guard response != .deny else {
                return denied(declinedMessage(display.label), risk: risk, category: category)
            }
            return .allow(risk: risk, category: category)
        }

        // 2) A privacy command with an explicit per-command level keeps it —
        //    the 1.x setting is a user decision and still wins.
        if let legacy = strictestStoredLevel(for: classification.legacyCommands) {
            // A 1.x per-command choice decides the privacy dimension. It must
            // NOT swallow the rest of the line: `apple-photos list && rm -rf /`
            // is still a recursive delete, so when the analyser found an
            // independent reason the stricter of the two levels wins.
            let level: OffloadPermissionLevel
            if classification.hasNonPrivacyRisk {
                let policy = Self.policyLevel(mode: mode, risk: risk)
                level = OffloadPermissionLevel.strictest([legacy, policy]) ?? legacy
            } else {
                level = legacy
            }
            return await apply(level, classification: classification, toolName: toolName,
                               display: display, fullCommand: fullCommand,
                               legacyCommand: strictestStoredCommand(for: classification.legacyCommands),
                               sessionKey: sessionKey, context: context)
        }

        // 3) Category override ("Always Allow / Ask once / Never …") beats the
        //    global mode.
        if let category, let override = effectiveOverride(for: category) {
            return await apply(override, classification: classification, toolName: toolName,
                               display: display, fullCommand: fullCommand,
                               legacyCommand: nil, sessionKey: sessionKey, context: context)
        }

        // 4) Global mode + risk.
        let level = Self.policyLevel(mode: mode, risk: risk)
        return await apply(level, classification: classification, toolName: toolName,
                           display: display, fullCommand: fullCommand,
                           legacyCommand: nil, sessionKey: sessionKey, context: context)
    }

    // MARK: - Applying a level

    private func apply(_ level: OffloadPermissionLevel,
                       classification: ToolCallClassification,
                       toolName: String,
                       display: (label: String, description: String),
                       fullCommand: String,
                       legacyCommand: String?,
                       sessionKey: String,
                       context: PermissionRunContext) async -> PermissionDecision {
        let risk = classification.risk
        let category = classification.category

        switch level {
        case .followGlobal:
            let fallback = Self.policyLevel(mode: mode, risk: risk)
            return await apply(fallback, classification: classification, toolName: toolName,
                               display: display, fullCommand: fullCommand,
                               legacyCommand: legacyCommand, sessionKey: sessionKey, context: context)

        case .bypass:
            return .allow(risk: risk, category: category)

        case .notAllowed:
            logger.info("Denied (Never Allow): \(toolName) \(classification.summary.prefix(80))")
            return denied(neverAllowedMessage(display.label), risk: risk, category: category)

        case .askOnce, .askEveryTime:
            let key = grantKey(category: category, legacyCommand: legacyCommand)
            // "Ask once per session" is already satisfied by an earlier grant.
            // [T-permission-session-grant] So is "ask every time" once the user
            // explicitly answered "Allow for This Session": that answer was
            // stored but never read on this level, so the same prompt came
            // straight back on the next system-file write.
            if sessionGrants[sessionKey]?.contains(key) == true {
                return .allow(risk: risk, category: category)
            }
            // Unattended runs (sub agent, scheduled job, Shortcut, background)
            // cannot answer a sheet — deny at once instead of blocking for five
            // minutes and timing the whole job out (spec §5.7-4).
            guard context.canReachUser else {
                logger.info("Denied (no one to ask): \(toolName) helper=\(context.isSubAgent)")
                return denied(unattendedMessage(display.label), risk: risk, category: category)
            }

            // [T-permission-session-grant] Wait for our turn at the sheet, then
            // look again: parallel tool calls queue here, and the answer to the
            // prompt in front of us ("this session" / "always") may already
            // cover this one. Without the re-check every queued call showed
            // the same sheet again right after it was answered.
            guard await promptSlots.acquire() else {
                return denied(declinedMessage(display.label), risk: risk, category: category)
            }
            guard !Task.isCancelled else {
                promptSlots.release()
                return denied(declinedMessage(display.label), risk: risk, category: category)
            }
            if sessionGrants[sessionKey]?.contains(key) == true
                || legacyCommand.map({ permissionLevel(for: $0) == .bypass }) == true
                || category.map({ overrideLevel(for: $0) == .bypass }) == true {
                promptSlots.release()
                return .allow(risk: risk, category: category)
            }

            let allowsAlways = category != nil || legacyCommand != nil
            let response = await requestApproval(
                risk: risk, category: category, displayLabel: display.label,
                description: display.description, summary: classification.summary,
                details: classification.details, fullCommand: fullCommand,
                allowsAlways: allowsAlways)

            switch response {
            case .deny:
                logger.info("Denied by user: \(toolName)")
                return denied(declinedMessage(display.label), risk: risk, category: category)
            case .allowOnce:
                return .allow(risk: risk, category: category)
            case .allowSession:
                sessionGrants[sessionKey, default: []].insert(key)
                logger.info("Session grant: \(key) for \(sessionKey.prefix(8))")
                return .allow(risk: risk, category: category)
            case .alwaysAllow:
                if let legacyCommand {
                    setPermissionLevel(.bypass, for: legacyCommand)
                } else if let category {
                    setOverride(.bypass, for: category)
                }
                logger.info("Always allow: \(key)")
                return .allow(risk: risk, category: category)
            }
        }
    }

    // MARK: - Prompt plumbing

    private func requestApproval(risk: ToolRisk,
                                 category: PermissionCategory?,
                                 displayLabel: String,
                                 description: String,
                                 summary: String,
                                 details: [String],
                                 fullCommand: String,
                                 allowsAlways: Bool) async -> PermissionResponse {
        // The prompt slot is acquired by the caller (see `apply`).
        let requestId = UUID().uuidString
        let response = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<PermissionResponse, Never>) in
            let request = PermissionRequest(
                id: requestId,
                commandName: category?.rawValue ?? displayLabel,
                displayLabel: displayLabel,
                description: description,
                fullCommand: fullCommand,
                risk: risk,
                summary: summary,
                details: details,
                category: category,
                allowsAlways: allowsAlways && risk != .blocked,
                continuation: continuation
            )
            // Cancelled before the sheet came up (Stop while we were queued
            // behind another prompt): do not park a continuation nobody will
            // answer, and hand the slot to the next waiter.
            if Task.isCancelled {
                continuation.resume(returning: .deny)
                self.promptSlots.release()
                return
            }
            self.pendingRequest = request

            promptTimeoutTask?.cancel()
            promptTimeoutTask = Task { @MainActor [weak self] in
                // 5 minutes: long enough to read a privacy prompt, short enough
                // that a lost sheet cannot wedge the loop forever.
                try? await Task.sleep(nanoseconds: 300_000_000_000)
                guard !Task.isCancelled else { return }
                self?.finishPrompt(requestId, response: .deny)
            }
            }
        } onCancel: {
            // The user tapped Stop (or the run was torn down) while the sheet
            // was up: close it instead of leaving an orphaned modal that no
            // continuation is waiting for.
            Task { @MainActor [weak self] in
                self?.finishPrompt(requestId, response: .deny)
            }
        }
        return response
    }

    // Reserve the slot through the async handoff, even before the next request
    // is visible. Cancellation removes only its own waiter, never the owner.
    @MainActor final class PromptSlotQueue {
        private var occupied = false
        private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

        func acquire() async -> Bool {
            guard !Task.isCancelled else { return false }
            if !occupied { occupied = true; return true }
            let id = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled { continuation.resume(returning: false) }
                    else { waiters.append((id, continuation)) }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    guard let self, let index = self.waiters.firstIndex(where: { $0.id == id }) else { return }
                    self.waiters.remove(at: index).continuation.resume(returning: false)
                }
            }
        }

        func release() {
            if waiters.isEmpty { occupied = false }
            else { waiters.removeFirst().continuation.resume(returning: true) }
        }
    }

    private func finishPrompt(_ requestId: String, response: PermissionResponse) {
        guard let request = pendingRequest, request.id == requestId else { return }
        pendingRequest = nil
        promptTimeoutTask?.cancel()
        promptTimeoutTask = nil
        request.continuation.resume(returning: response)
        promptSlots.release()
    }

    // MARK: - UI response

    func respond(to requestId: String, response: PermissionResponse) {
        guard let request = pendingRequest, request.id == requestId else { return }
        // "Always allow" is not a valid answer for blocked risk; treat a stale
        // client that sends it anyway as a denial rather than an escalation.
        if request.risk == .blocked, response == .alwaysAllow {
            finishPrompt(requestId, response: .deny)
            return
        }
        finishPrompt(requestId, response: response)
    }

    // MARK: - Grants

    private func grantKey(category: PermissionCategory?, legacyCommand: String?) -> String {
        if let legacyCommand { return "cmd:\(legacyCommand)" }
        return "cat:\(category?.rawValue ?? "unknown")"
    }

    // MARK: - Session reset

    func resetSessionGrants(for sessionId: String) {
        sessionGrants.removeValue(forKey: PermissionRunContext.normalizedSessionId(sessionId))
    }

    func resetAllSessionGrants() {
        sessionGrants.removeAll()
    }

    // MARK: - Presentation helpers

    private func displayInfo(toolName: String, classification: ToolCallClassification) -> (label: String, description: String) {
        if let command = classification.legacyCommands.first,
           let info = Self.allCommands.first(where: { $0.name == command }) {
            return (info.displayLabel, info.description)
        }
        switch toolName {
        case "shell_execute":
            return (AppLocalized("Shell Command"),
                    AppLocalized("Run a command in the Linux environment."))
        case "file_write", "file_edit":
            return (AppLocalized("File Write"),
                    AppLocalized("Create or modify a file."))
        case "browser_use":
            return (AppLocalized("Browser Action"),
                    AppLocalized("Control the in-app browser."))
        case "memory_write":
            return (AppLocalized("Memory Write"),
                    AppLocalized("Save something to the assistant's memory."))
        case "subagent_task":
            return (AppLocalized("Sub Agent"),
                    AppLocalized("Start another agent that works on its own."))
        default:
            if let category = classification.category {
                return (category.title, "")
            }
            return (toolName, "")
        }
    }

    /// `- old` / `+ new` lines, each side capped so a huge edit stays readable.
    private static func diffPreview(old: String, new: String, cap: Int = 30) -> String {
        func side(_ text: String, _ mark: String) -> String {
            let lines = text.components(separatedBy: "\n")
            var out = lines.prefix(cap).map { mark + " " + $0 }.joined(separator: "\n")
            if lines.count > cap { out += "\n\(mark) … (\(lines.count - cap) more lines)" }
            return out
        }
        return side(old, "-") + "\n" + side(new, "+")
    }

    private func previewCommand(toolName: String, args: [String: Any], classification: ToolCallClassification) -> String {
        if toolName == "shell_execute", let command = args["command"] as? String {
            return command
        }
        // [T-change-review] Show the change itself, so an "ask every time"
        // file-write permission doubles as a review step.
        if toolName == "file_edit", let path = args["path"] as? String,
           let old = args["old_string"] as? String, let new = args["new_string"] as? String {
            return "file_edit \(path)\n" + Self.diffPreview(old: old, new: new)
        }
        if toolName == "file_write", let path = args["path"] as? String, let content = args["content"] as? String {
            let lines = content.components(separatedBy: "\n")
            var shown = lines.prefix(40).map { "+ " + $0 }.joined(separator: "\n")
            if lines.count > 40 { shown += "\n… (\(lines.count - 40) more lines)" }
            let mode = (args["mode"] as? String) == "append" ? "append" : "write"
            return "file_write (\(mode)) \(path), \(content.utf8.count) bytes\n" + shown
        }
        var parts = [toolName]
        for key in ["action", "path", "file_path", "url", "query", "script"] {
            if let value = args[key] as? String, !value.isEmpty {
                parts.append("--\(key) \(String(value.prefix(200)))")
            }
        }
        return parts.joined(separator: " ")
    }

    private func strictestStoredLevel(for commands: [String]) -> OffloadPermissionLevel? {
        let levels = commands.compactMap { storedPermissionLevel(for: $0) }
        return OffloadPermissionLevel.strictest(levels)
    }

    private func strictestStoredCommand(for commands: [String]) -> String? {
        let pairs = commands.compactMap { cmd -> (String, OffloadPermissionLevel)? in
            guard let level = storedPermissionLevel(for: cmd) else { return nil }
            return (cmd, level)
        }
        return pairs.max(by: { $0.1.severity < $1.1.severity })?.0
    }

    // MARK: - Denial copy

    private func denied(_ message: String, risk: ToolRisk, category: PermissionCategory?) -> PermissionDecision {
        PermissionDecision(allowed: false, message: message,
                           uiMessage: AppLocalized("Blocked by permission settings"),
                           risk: risk, category: category)
    }

    private func openPermissionsLink() -> String {
        "[Open Permissions](minis://settings/permissions)"
    }

    private func neverAllowedMessage(_ label: String) -> String {
        let format = AppLocalized("Permission denied: %@ is set to Never Allow. The call was not executed and nothing changed. Do not retry; tell the user which setting to change, or point them at %@.")
        return String(format: format, label, openPermissionsLink())
    }

    private func declinedMessage(_ label: String) -> String {
        let format = AppLocalized("Permission denied: the user declined %@. The call was not executed. Do not retry the same call in this turn; ask the user what they want instead, or point them at %@.")
        return String(format: format, label, openPermissionsLink())
    }

    private func unattendedMessage(_ label: String) -> String {
        let format = AppLocalized("Permission denied: %@ needs the user's approval, and this run cannot ask (%@). The call was not executed. Do not wait or retry in a loop: finish the rest of the work, and tell the user this step needs them to approve it in the app (Settings → Permissions, %@).")
        let context = AppLocalized("background or sub agent run")
        return String(format: format, label, context, openPermissionsLink())
    }
}

// MARK: - Device capabilities shared by Permissions and Linux Acceleration

@MainActor
final class PermissionDeviceCapabilities: ObservableObject {
    static let shared = PermissionDeviceCapabilities()

    /// [T-device-capabilities-probe] What the host filesystem lets this
    /// process do outside its container.
    enum FileAccess: Sendable {
        case unknown, none, readOnly, readWrite
    }

    @Published private(set) var isJailbroken: Bool = false
    @Published private(set) var lastProbe: Date?
    @Published private(set) var fileAccess: FileAccess = .unknown
    @Published private(set) var rootExecution: Bool?
    @Published private(set) var isProbing = false

    private init() { probe() }

    func probe() {
        guard !isProbing else { return }
        isProbing = true
        lastProbe = Date()
        // The first access is from a Form expansion or a Permissions render.
        // Even the marker checks and the first signature mapping can block.
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let markers = ["/var/jb", "/usr/libexec/cydia", "/Applications/Cydia.app",
                           "/private/var/lib/dpkg", "/usr/sbin/sshd"]
            let found = markers.contains { fm.fileExists(atPath: $0) }
                || ProcessInfo.processInfo.environment["JB_ROOT"] != nil
            let deviceShell = DeviceEnvironmentInfo.shared.supportsDeviceShell
            let visible = found || deviceShell
            if visible {
                // Warm the immutable signing cache before making those rows
                // visible. Show categories without waiting for the root test.
                _ = SigningEntitlements.current
                DispatchQueue.main.async {
                    if !self.isJailbroken { self.isJailbroken = true }
                }
            }
            let access = Self.probeFileAccess()
            let root = deviceShell ? DeviceRootExecution.probe() : false
            // The same serial queue preserves publication order even if the
            // root test returns immediately. No subsequent probe starts early.
            DispatchQueue.main.async {
                if self.isJailbroken != visible { self.isJailbroken = visible }
                self.fileAccess = access
                self.rootExecution = root
                self.isProbing = false
            }
        }
    }

    /// Read: list a directory a sandboxed app cannot see. Write: create and
    /// remove a file there. Runs as the app's own uid (mobile), which is what
    /// file tools use.
    nonisolated static func probeFileAccess() -> FileAccess {
        let fm = FileManager.default
        // READ: can the app list a system directory outside its sandbox? A
        // sandboxed App Store build cannot; a jailbroken / TrollStore process
        // can. Try a few that exist on every device so a single missing one
        // (roothide relocates some) does not read as "no access".
        // [T-sandbox-detect] Only directories the app sandbox refuses: /usr/lib
        // and /private/etc are readable from inside the sandbox too, so they
        // made every sandboxed install look like it had system read access.
        let readProbes = ["/private/var/mobile/Library", "/private/var/containers/Bundle/Application",
                          "/private/var/mobile"]
        let canRead = readProbes.contains { (try? fm.contentsOfDirectory(atPath: $0)) != nil }
        guard canRead else { return .none }

        // WRITE: try the jailbreak's own writable temp first (that is what a
        // real system write would use), then the device write allowlist. A
        // read-only (TrollStore-no-jailbreak) install lands on .readOnly.
        var writeProbes: [String] = []
        if let root = DeviceEnvironmentInfo.shared.jailbreakRoot, root != "/" {
            writeProbes.append(root + "/tmp")
            writeProbes.append(root + "/var/mobile")
        }
        writeProbes.append(contentsOf: ["/var/tmp", "/var/mobile"])
        for dir in writeProbes {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { continue }
            let probePath = dir + "/.minis-rw-probe-\(getpid())"
            if fm.createFile(atPath: probePath, contents: Data("probe".utf8)) {
                try? fm.removeItem(atPath: probePath)
                return .readWrite
            }
        }
        return .readOnly
    }
}
