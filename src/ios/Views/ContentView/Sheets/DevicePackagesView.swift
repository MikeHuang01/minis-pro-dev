//
//  DevicePackagesView.swift
//  Minis
//
//  [T-device-packages] "Packages" screen for the jailbreak's Debian package
//  manager (dpkg / apt). Lists installed packages, searches the configured
//  repositories, shows a package's control fields and files, and installs or
//  removes ONE package at a time.
//
//  Every change goes through the same guarded flow:
//    1. confirmation alert,
//    2. `apt-get -s …` simulation, whose Inst/Remv/Purg lines are listed,
//    3. second confirmation,
//    4. the real `apt-get -y …`, streamed into a log view.
//  "Update sources" changes no package, so it has nothing to simulate: it is
//  confirmed once and then streamed into the same log. Unlike install/remove,
//  it refreshes only the official Procursus source in an isolated apt config;
//  Sileo/user/third-party sources and their cached lists are left untouched.
//  There is deliberately no "upgrade everything" entry point.
//
//  Commands run through `DeviceShellExecutor.run` on a background queue (the
//  same posix_spawn path the agent's device shell uses, root when the user left
//  "Run Device Commands as Root" on). Without a device shell the screen only
//  explains why.
//

import SwiftUI

// MARK: - Models  // [T-device-packages]

/// One row of `dpkg-query -W` that is actually installed.
struct DevicePackage: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let version: String
    let status: String
    let summary: String
}

/// One line of `apt-cache search`.
struct DeviceRepoPackage: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let summary: String
}

/// One `Inst` / `Remv` / `Purg` line of an `apt-get -s` simulation.
struct DevicePackageChange: Identifiable, Hashable {
    enum Kind: Hashable {
        case install, upgrade, remove, purge
    }

    let id: Int
    let kind: Kind
    let name: String
    let detail: String
}

/// One control field (`Key: value`) of a package stanza.
struct DevicePackageField: Identifiable, Hashable {
    let id: Int
    let key: String
    let value: String
}

/// What the guarded flow is about to do. Package names are validated before an
/// action is ever built, and always shell-quoted.
enum DevicePackageAction: Equatable {
    case install(String)
    case remove(String)
    case updateSources

    var packageName: String? {
        switch self {
        case .install(let name), .remove(let name): return name
        case .updateSources: return nil
        }
    }

    /// nil for `apt-get update`, which changes no package.
    var simulationCommand: String? {
        switch self {
        case .install(let name):
            return "apt-get -s install " + DeviceShellExecutor.shellQuote(name)
        case .remove(let name):
            return "apt-get -s remove " + DeviceShellExecutor.shellQuote(name)
        case .updateSources:
            return nil
        }
    }

    /// The real command. Non-interactive: there is no TTY, so dpkg must never
    /// stop on a conffile prompt (keep the local file, take the default).
    var realCommand: String {
        let apt = "DEBIAN_FRONTEND=noninteractive apt-get -y"
            + " -o " + DeviceShellExecutor.shellQuote("Dpkg::Options::=--force-confdef")
            + " -o " + DeviceShellExecutor.shellQuote("Dpkg::Options::=--force-confold")
        switch self {
        case .install(let name):
            return apt + " install " + DeviceShellExecutor.shellQuote(name)
        case .remove(let name):
            return apt + " remove " + DeviceShellExecutor.shellQuote(name)
        case .updateSources:
            return DevicePackageRefreshPolicy.updateScript
        }
    }

    /// Short summary for the log header. The update action runs a small shell
    /// script; showing the whole script as if it were the apt command is noise.
    var commandSummary: String {
        switch self {
        case .updateSources:
            return "apt-get update (official Procursus source only)"
        default:
            return realCommand
        }
    }

    var timeout: TimeInterval {
        switch self {
        case .updateSources: return 300
        case .install, .remove: return 900
        }
    }

    var displayTitle: String {
        switch self {
        case .install(let name): return AppLocalized("Install \(name)")
        case .remove(let name): return AppLocalized("Remove \(name)")
        case .updateSources: return AppLocalized("Update Sources")
        }
    }
}

// MARK: - Shell + parsing helpers  // [T-device-packages]

enum DevicePackageShell {
    /// Runs `command` off the main thread. `onLine` and `completion` are called
    /// on the main queue; every line is delivered before `completion`.
    static func run(_ command: String,
                    timeout: TimeInterval,
                    handle: DeviceShellProcessHandle,
                    onLine: ((String) -> Void)? = nil,
                    completion: @escaping (DeviceShellExecutor.Result) -> Void) {
        // No TTY and no inherited stdin: anything that would prompt reads EOF.
        let script = "exec </dev/null; " + command
        DispatchQueue.global(qos: .userInitiated).async {
            let result = DeviceShellExecutor.run(
                script,
                timeout: timeout,
                handle: handle,
                onLine: { line in
                    guard let onLine = onLine else { return }
                    DispatchQueue.main.async { onLine(line) }
                },
                onPartial: { _ in }
            )
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Debian package names (plus the upper case some jailbreak repos use and an
    /// optional `:arch`). Anything else is never passed to apt.
    static func isValidPackageName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 200 else { return false }
        return name.range(of: "^[A-Za-z0-9][A-Za-z0-9+._:-]*$", options: .regularExpression) != nil
    }

    static func isInstalledStatus(_ status: String) -> Bool {
        let words = status.split(separator: " ").map(String.init)
        return words.last == "installed"
    }

    /// `${Package}\t${Version}\t${Status}\t${Description}\n`. A multi-line
    /// Description continues on lines that start with a space; those are skipped.
    static func parseInstalled(_ output: String) -> [DevicePackage] {
        var result: [DevicePackage] = []
        var seen = Set<String>()
        for rawLine in output.components(separatedBy: "\n") {
            guard let first = rawLine.first, first != " ", first != "\t" else { continue }
            let parts = rawLine.components(separatedBy: "\t")
            guard parts.count >= 3 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            let status = parts[2].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, isInstalledStatus(status), !seen.contains(name) else { continue }
            seen.insert(name)
            let summary = parts.count >= 4
                ? parts[3...].joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            result.append(DevicePackage(name: name,
                                        version: parts[1].trimmingCharacters(in: .whitespaces),
                                        status: status,
                                        summary: summary))
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// `name - summary` per line.
    static func parseSearch(_ output: String, query: String) -> [DeviceRepoPackage] {
        var result: [DeviceRepoPackage] = []
        var seen = Set<String>()
        for line in output.components(separatedBy: "\n") {
            guard let separator = line.range(of: " - ") else { continue }
            let name = String(line[..<separator.lowerBound]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains(" "), !seen.contains(name) else { continue }
            seen.insert(name)
            let summary = String(line[separator.upperBound...]).trimmingCharacters(in: .whitespaces)
            result.append(DeviceRepoPackage(name: name, summary: summary))
        }
        // Exact name first, then names containing the query, then the rest.
        let lowered = query.lowercased()
        func rank(_ item: DeviceRepoPackage) -> Int {
            let name = item.name.lowercased()
            if name == lowered { return 0 }
            if name.contains(lowered) { return 1 }
            return 2
        }
        return result.sorted { lhs, rhs in
            let l = rank(lhs), r = rank(rhs)
            if l != r { return l < r }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    static func parseSimulation(_ output: String) -> [DevicePackageChange] {
        var changes: [DevicePackageChange] = []
        for line in output.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let tokens = trimmed.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard tokens.count >= 2 else { continue }
            let verb = String(tokens[0])
            let name = String(tokens[1])
            let rest = tokens.count > 2 ? String(tokens[2]) : ""
            let kind: DevicePackageChange.Kind
            switch verb {
            case "Inst": kind = rest.hasPrefix("[") ? .upgrade : .install
            case "Remv": kind = .remove
            case "Purg": kind = .purge
            default: continue
            }
            changes.append(DevicePackageChange(id: changes.count, kind: kind, name: name, detail: rest))
        }
        return changes
    }

    /// apt's own warnings / errors (`W:`, `E:`, `WARNING:`), shown above the
    /// change list so an essential-package warning is never buried.
    static func warnings(in output: String) -> [String] {
        output.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("W:") || $0.hasPrefix("E:") || $0.hasPrefix("WARNING") }
    }

    /// First stanza of `apt-cache show` / `dpkg-query -s` output.
    static func parseStanza(_ text: String) -> [DevicePackageField] {
        var keys: [String] = []
        var values: [String] = []
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            if line.isEmpty {
                if keys.isEmpty { continue } else { break }
            }
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                guard !values.isEmpty else { continue }
                var continuation = line.trimmingCharacters(in: .whitespaces)
                if continuation == "." { continuation = "" }
                values[values.count - 1] += "\n" + continuation
            } else if let colon = line.firstIndex(of: ":") {
                let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                guard !key.isEmpty, !key.contains(" ") else { continue }
                keys.append(key)
                values.append(value)
            }
        }
        var fields: [DevicePackageField] = []
        for index in keys.indices {
            fields.append(DevicePackageField(id: index, key: keys[index], value: values[index]))
        }
        return fields
    }
}

// MARK: - Store (availability, installed list, repository search)  // [T-device-packages]

final class DevicePackagesStore: ObservableObject {
    enum Availability: Equatable {
        case checking
        case noDeviceShell
        case noShellBinary
        case noPackageManager
        case available
    }

    @Published private(set) var availability: Availability = .checking
    @Published private(set) var installed: [DevicePackage] = []
    @Published private(set) var installedNames: Set<String> = []
    @Published private(set) var isLoadingInstalled = false
    @Published private(set) var installedError: String?
    @Published private(set) var searchResults: [DeviceRepoPackage] = []
    @Published private(set) var isSearching = false
    @Published private(set) var searchError: String?
    @Published private(set) var lastSearchedQuery: String?

    static let maxSearchResults = 500

    private var started = false
    private var isChecking = false
    private var searchHandle: DeviceShellProcessHandle?

    func start() {
        guard !started else { return }
        started = true
        checkAvailability()
    }

    /// `DeviceEnvironmentInfo.shared` may probe synchronously, and the dpkg/apt
    /// check spawns a shell, so both run off the main thread.
    func checkAvailability() {
        guard !isChecking else { return }
        isChecking = true
        if availability != .available { availability = .checking }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let next: Availability
            if !DeviceEnvironmentInfo.shared.supportsDeviceShell {
                next = .noDeviceShell
            } else if !DeviceShellExecutor.hasShell {
                next = .noShellBinary
            } else {
                let probe = DeviceShellExecutor.run(
                    "exec </dev/null; command -v dpkg-query >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1 && command -v apt-cache >/dev/null 2>&1",
                    timeout: 15,
                    handle: DeviceShellProcessHandle(),
                    onLine: { _ in },
                    onPartial: { _ in }
                )
                next = (probe.exitCode == 0 && !probe.timedOut) ? .available : .noPackageManager
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isChecking = false
                let wasAvailable = self.availability == .available
                self.availability = next
                if next == .available && (!wasAvailable || self.installed.isEmpty) {
                    self.loadInstalled()
                }
            }
        }
    }

    func loadInstalled() {
        guard availability == .available, !isLoadingInstalled else { return }
        isLoadingInstalled = true
        installedError = nil
        let command = "dpkg-query -W -f='${Package}\\t${Version}\\t${Status}\\t${Description}\\n'"
        DevicePackageShell.run(command, timeout: 60, handle: DeviceShellProcessHandle(), completion: { [weak self] result in
            guard let self = self else { return }
            self.isLoadingInstalled = false
            let packages = DevicePackageShell.parseInstalled(result.output)
            if packages.isEmpty && (result.exitCode != 0 || result.timedOut) {
                let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                self.installedError = output.isEmpty
                    ? AppLocalized("dpkg-query failed with exit code \(result.exitCode).")
                    : output
                return
            }
            self.installed = packages
            self.installedNames = Set(packages.map { $0.name })
        })
    }

    func search(_ rawQuery: String) {
        guard availability == .available else { return }
        // A leading dash would be read as an apt-cache option.
        var query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        while query.hasPrefix("-") { query.removeFirst() }
        query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return }

        searchHandle?.cancel()
        let handle = DeviceShellProcessHandle()
        searchHandle = handle
        isSearching = true
        searchError = nil
        let command = "apt-cache search " + DeviceShellExecutor.shellQuote(query)
        DevicePackageShell.run(command, timeout: 60, handle: handle, completion: { [weak self] result in
            guard let self = self, self.searchHandle === handle else { return }
            self.searchHandle = nil
            self.isSearching = false
            self.lastSearchedQuery = query
            let parsed = DevicePackageShell.parseSearch(result.output, query: query)
            if parsed.isEmpty && (result.exitCode != 0 || result.timedOut) {
                let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                self.searchError = output.isEmpty
                    ? AppLocalized("apt-cache search failed with exit code \(result.exitCode).")
                    : output
                self.searchResults = []
                return
            }
            self.searchResults = Array(parsed.prefix(DevicePackagesStore.maxSearchResults))
        })
    }

    func cancelSearch() {
        searchHandle?.cancel()
        searchHandle = nil
        isSearching = false
    }
}

// MARK: - Guarded operation (confirm → simulate → confirm → run)  // [T-device-packages]

final class DevicePackageOperation: ObservableObject {
    enum Stage: Equatable {
        case idle, simulating, review, simulationFailed, running, finished
    }

    // Bound directly by the alerts and the sheet.
    @Published var showFirstConfirm = false
    @Published var showSecondConfirm = false
    @Published var showSheet = false

    @Published private(set) var pendingAction: DevicePackageAction?
    @Published private(set) var action: DevicePackageAction?
    @Published private(set) var stage: Stage = .idle
    @Published private(set) var changes: [DevicePackageChange] = []
    @Published private(set) var warnings: [String] = []
    @Published private(set) var simulationOutput = ""
    @Published private(set) var simulationExitCode = 0
    @Published private(set) var logLines: [String] = []
    @Published private(set) var exitCode = 0
    @Published private(set) var timedOut = false

    /// Called on the main queue after a real command finished (success or not),
    /// even when the view that started it is gone, so lists can refresh.
    var onComplete: (() -> Void)?

    static let maxLogLines = 5000
    private var refreshConfirmed = false
    private(set) var refreshSignatureFailure = false

    private var handle: DeviceShellProcessHandle?

    var isBusy: Bool { stage == .simulating || stage == .running }

    var hasPendingResult: Bool { (stage == .running || stage == .finished) && !showSheet }

    var succeeded: Bool {
        guard stage == .finished else { return false }
        if case .updateSources? = action {
            return refreshConfirmed
        }
        return exitCode == 0 && !timedOut
    }

    var fullLog: String { logLines.joined(separator: "\n") }

    // Step 1: ask.
    func request(_ action: DevicePackageAction) {
        guard !showSheet, !isBusy, !showFirstConfirm else { return }
        if let name = action.packageName, !DevicePackageShell.isValidPackageName(name) { return }
        pendingAction = action
        showFirstConfirm = true
    }

    /// `pendingAction` is left in place so the alert keeps its title while it
    /// animates out; the next `request` overwrites it.
    func cancelRequest() {}

    // Step 2: simulate (or, for `apt-get update`, run).
    func confirmFirst() {
        guard let action = pendingAction, !isBusy, !showSheet else { return }
        self.action = action
        refreshConfirmed = false
        refreshSignatureFailure = false
        changes = []
        warnings = []
        simulationOutput = ""
        simulationExitCode = 0
        logLines = []
        exitCode = 0
        timedOut = false
        stage = action.simulationCommand == nil ? .running : .simulating
        // Let the alert finish dismissing before the sheet is presented
        // (iOS 14 presents a UIAlertController and drops a sheet requested
        // while it is still on screen).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self = self, self.action == action else { return }
            self.showSheet = true
            if let command = action.simulationCommand {
                self.runSimulation(command)
            } else {
                self.runReal()
            }
        }
    }

    private func runSimulation(_ command: String) {
        let handle = DeviceShellProcessHandle()
        self.handle = handle
        DevicePackageShell.run(command, timeout: 120, handle: handle, completion: { [weak self] result in
            guard let self = self, self.handle === handle else { return }
            self.handle = nil
            guard self.stage == .simulating else { return }
            self.simulationOutput = result.output
            self.simulationExitCode = result.exitCode
            self.changes = DevicePackageShell.parseSimulation(result.output)
            self.warnings = DevicePackageShell.warnings(in: result.output)
            self.stage = (result.exitCode == 0 && !result.timedOut) ? .review : .simulationFailed
        })
    }

    // Step 3: second confirmation (alert inside the sheet).
    func requestApply() {
        guard stage == .review, !changes.isEmpty else { return }
        showSecondConfirm = true
    }

    // Step 4: the real command, streamed.
    func confirmApply() {
        guard stage == .review, !changes.isEmpty else { return }
        runReal()
    }

    private func runReal() {
        guard let action = action else { return }
        stage = .running
        logLines = ["$ " + action.commandSummary]
        let handle = DeviceShellProcessHandle()
        self.handle = handle
        let completionHook = onComplete
        DevicePackageShell.run(
            action.realCommand,
            timeout: action.timeout,
            handle: handle,
            onLine: { [weak self] line in
                guard let self = self, self.handle === handle else { return }
                self.appendLog(line)
            },
            completion: { [weak self] result in
                if let self = self, self.handle === handle {
                    self.handle = nil
                    if case .updateSources = action {
                        // Use the command result, not the 5,000-line display window
                        // which drops earlier diagnostics and progress redraws.
                        self.refreshConfirmed = DevicePackageRefreshPolicy.success(exitCode: result.exitCode, timedOut: result.timedOut, output: result.output)
                        self.refreshSignatureFailure = DevicePackageRefreshPolicy.signatureFailure(result.output)
                    }
                    self.exitCode = result.exitCode
                    self.timedOut = result.timedOut
                    self.stage = .finished
                }
                completionHook?()
            }
        )
    }

    private func appendLog(_ raw: String) {
        // `\r` progress redraws: keep the last segment only.
        let segments = raw.split(separator: "\r", omittingEmptySubsequences: true)
        let line = segments.last.map(String.init) ?? ""
        logLines.append(line)
        if logLines.count > DevicePackageOperation.maxLogLines {
            logLines.removeFirst(logLines.count - DevicePackageOperation.maxLogLines)
        }
    }

    /// The sheet went away (button or swipe). A simulation is cancelled; a real
    /// apt run is never killed half-way — it keeps running and the host view
    /// offers to show its log again.
    func sheetDismissed() {
        showSheet = false
        showSecondConfirm = false
        switch stage {
        case .simulating:
            handle?.cancel()
            handle = nil
            reset()
        case .running:
            break
        case .idle, .review, .simulationFailed, .finished:
            reset()
        }
    }

    func reopenSheet() {
        guard stage == .running || stage == .finished else { return }
        showSheet = true
    }

    private func reset() {
        stage = .idle
        action = nil
        changes = []
        warnings = []
        simulationOutput = ""
        logLines = []
    }

    // MARK: Copy

    var firstConfirmTitle: String {
        switch pendingAction {
        case .install(let name)?: return AppLocalized("Install \(name)?")
        case .remove(let name)?: return AppLocalized("Remove \(name)?")
        case .updateSources?: return AppLocalized("Update Sources?")
        case nil: return AppLocalized("Packages")
        }
    }

    var firstConfirmMessage: String {
        switch pendingAction {
        case .install?:
            return AppLocalized("Minis will first simulate the installation and list every package that would change. Nothing is modified until you confirm again.")
        case .remove?:
            return AppLocalized("Minis will first simulate the removal and list every package that would change. Nothing is modified until you confirm again.")
        case .updateSources?:
            return AppLocalized("Refreshes only the signed official Procursus package lists. Third-party sources are skipped; nothing is installed or removed.")
        case nil:
            return ""
        }
    }

    var secondConfirmTitle: String {
        switch action {
        case .remove?: return AppLocalized("Remove Now?")
        default: return AppLocalized("Install Now?")
        }
    }

    var secondConfirmMessage: String {
        AppLocalized("\(changes.count) package change(s) will be applied to this device with apt-get. This cannot be undone from Minis.")
    }
}

// MARK: - Operation host (first alert + sheet)  // [T-device-packages]

private struct DevicePackageOperationHost: ViewModifier {
    @ObservedObject var operation: DevicePackageOperation

    func body(content: Content) -> some View {
        content
            .compatAlert(operation.firstConfirmTitle,
                         isPresented: $operation.showFirstConfirm,
                         message: operation.firstConfirmMessage) {
                CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {
                    operation.cancelRequest()
                }
                CompatAlertAction(AppLocalized("Continue")) {
                    operation.confirmFirst()
                }
            }
            .sheet(isPresented: $operation.showSheet, onDismiss: {
                operation.sheetDismissed()
            }) {
                DevicePackageOperationSheet(operation: operation)
            }
    }
}

/// Row shown while a real apt run continues after its sheet was swiped away.
private struct DevicePackageOperationBanner: View {
    @ObservedObject var operation: DevicePackageOperation

    var body: some View {
        if operation.hasPendingResult {
            Section {
                Button(action: { operation.reopenSheet() }) {
                    HStack(spacing: 10) {
                        if operation.stage == .running {
                            ProgressView()
                        } else {
                            Image(systemName: CompatSymbol.resolve(operation.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"))
                                .foregroundColor(operation.succeeded ? .green : .orange)
                        }
                        Text(operation.stage == .running
                             ? AppLocalized("A package operation is running. Show Log")
                             : AppLocalized("Package operation finished. Show Log"))
                            .foregroundColor(.accentColor)
                    }
                }
            }
        }
    }
}

// MARK: - Operation sheet (simulation review + log)  // [T-device-packages]

private struct DevicePackageOperationSheet: View {
    @ObservedObject var operation: DevicePackageOperation

    var body: some View {
        CompatNavigationStack {
            content
                .navigationTitle(operation.action?.displayTitle ?? AppLocalized("Packages"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        if operation.stage != .running {
                            Button(closeTitle) { operation.showSheet = false }
                        }
                    }
                }
        }
        .compat14InteractiveDismissDisabled(operation.stage == .running)
        .compatAlert(operation.secondConfirmTitle,
                     isPresented: $operation.showSecondConfirm,
                     message: operation.secondConfirmMessage) {
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {}
            CompatAlertAction(applyTitle, role: .destructive) {
                operation.confirmApply()
            }
        }
    }

    private var closeTitle: String {
        switch operation.stage {
        case .finished: return AppLocalized("Done")
        default: return AppLocalized("Cancel")
        }
    }

    private var applyTitle: String {
        switch operation.action {
        case .remove?: return AppLocalized("Remove")
        default: return AppLocalized("Install")
        }
    }

    @ViewBuilder
    private var content: some View {
        switch operation.stage {
        case .idle, .simulating:
            VStack(spacing: 14) {
                Spacer()
                ProgressView()
                Text(AppLocalized("Simulating with apt-get…"))
                    .foregroundColor(.secondary)
                if let command = operation.action?.simulationCommand {
                    Text(command)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)
        case .review, .simulationFailed:
            reviewList
        case .running, .finished:
            logView
        }
    }

    // MARK: Review

    private var reviewList: some View {
        List {
            if operation.stage == .simulationFailed {
                Section {
                    Label(AppLocalized("The simulation failed (exit code \(operation.simulationExitCode)). Nothing was changed."),
                          systemImage: CompatSymbol.resolve("xmark.octagon.fill"))
                        .foregroundColor(.red)
                }
            }

            if !operation.warnings.isEmpty {
                Section(header: Text(AppLocalized("Warnings"))) {
                    ForEach(Array(operation.warnings.enumerated()), id: \.offset) { item in
                        Text(item.element)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.orange)
                    }
                }
            }

            if operation.stage == .review {
                if operation.changes.isEmpty {
                    Section {
                        Text(AppLocalized("Nothing would change. The package may already be in the requested state."))
                            .foregroundColor(.secondary)
                    }
                } else {
                    Section(header: Text(AppLocalized("Packages That Would Change (\(operation.changes.count))"))) {
                        ForEach(operation.changes) { change in
                            changeRow(change)
                        }
                    }
                }
            }

            Section {
                DisclosureGroup(AppLocalized("Simulation Output")) {
                    Text(operation.simulationOutput.isEmpty ? AppLocalized("(no output)") : operation.simulationOutput)
                        .font(.system(.caption2, design: .monospaced))
                        .compatTextSelection(.enabled)
                }
            }

            if operation.stage == .review && !operation.changes.isEmpty {
                Section {
                    Button(action: { operation.requestApply() }) {
                        HStack {
                            Spacer()
                            Text(applyActionLabel)
                                .fontWeight(.semibold)
                                .foregroundColor(isRemoval ? .red : .accentColor)
                            Spacer()
                        }
                    }
                }
            }
        }
        .compatInsetGroupedList()
    }

    private var isRemoval: Bool {
        if case .remove? = operation.action { return true }
        return false
    }

    private var applyActionLabel: String {
        switch operation.action {
        case .remove(let name)?: return AppLocalized("Remove \(name)…")
        case .install(let name)?: return AppLocalized("Install \(name)…")
        default: return AppLocalized("Continue")
        }
    }

    private func changeRow(_ change: DevicePackageChange) -> some View {
        let (label, symbol, color) = Self.style(for: change.kind)
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: CompatSymbol.resolve(symbol))
                .foregroundColor(color)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(change.name)
                        .font(.system(.body, design: .monospaced))
                    Spacer()
                    Text(label)
                        .font(.caption)
                        .foregroundColor(color)
                }
                if !change.detail.isEmpty {
                    Text(change.detail)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private static func style(for kind: DevicePackageChange.Kind) -> (String, String, Color) {
        switch kind {
        case .install: return (AppLocalized("Install"), "plus.circle.fill", .green)
        case .upgrade: return (AppLocalized("Upgrade"), "arrow.up.circle.fill", .blue)
        case .remove: return (AppLocalized("Remove"), "minus.circle.fill", .red)
        case .purge: return (AppLocalized("Purge"), "trash.circle.fill", .red)
        }
    }

    // MARK: Log

    private var logView: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(operation.logLines.enumerated()), id: \.offset) { item in
                            Text(item.element.isEmpty ? " " : item.element)
                                .font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Color.clear
                            .frame(height: 1)
                            .id("device-packages-log-bottom")
                    }
                    .padding(12)
                }
                .onChange(of: operation.logLines.count) { _ in
                    proxy.scrollTo("device-packages-log-bottom", anchor: .bottom)
                }
            }
            .background(Color(UIColor.secondarySystemBackground))

            Divider()

            statusBar
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
    }

    @ViewBuilder
    private var statusBar: some View {
        if operation.stage == .running {
            HStack(spacing: 10) {
                ProgressView()
                Text(AppLocalized("Running… Do not close Minis until apt-get finishes."))
                    .font(.footnote)
                    .foregroundColor(.secondary)
                Spacer()
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: CompatSymbol.resolve(operation.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"))
                        .foregroundColor(operation.succeeded ? .green : .orange)
                    Text(statusText)
                        .font(.footnote)
                    Spacer()
                    Button(action: { UIPasteboard.general.string = operation.fullLog }) {
                        Image(systemName: CompatSymbol.resolve("doc.on.doc"))
                    }
                    .accessibilityLabel(Text(AppLocalized("Copy Log")))
                }
                if !operation.succeeded && Self.looksLikeMissingRoot(operation.fullLog) {
                    Text(AppLocalized("apt-get could not get root access. Turn on “Run Device Commands as Root” in Settings and try again."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private var statusText: String {
        if operation.timedOut { return AppLocalized("Timed out. The command was stopped.") }
        if operation.succeeded {
            if case .updateSources? = operation.action {
                return AppLocalized("Official package lists refreshed.")
            }
            return AppLocalized("Finished successfully.")
        }
        if case .updateSources? = operation.action, operation.refreshSignatureFailure {
            let reason = R20UIStrings.text("软件源签名验证失败，请在包管理器中核对源与公钥。", "Repository signature verification failed. Check the source and its key in your package manager.")
            return operation.exitCode == 0 ? reason : reason + " " + AppLocalized("Failed with exit code \(operation.exitCode).")
        }
        if case .updateSources? = operation.action, operation.exitCode == 0 {
            return AppLocalized("Refresh not confirmed. Check the log.")
        }
        if operation.exitCode == 0 { return AppLocalized("Finished successfully.") }
        return AppLocalized("Failed with exit code \(operation.exitCode).")
    }

    private static func looksLikeMissingRoot(_ log: String) -> Bool {
        let lowered = log.lowercased()
        return lowered.contains("are you root") || lowered.contains("could not open lock file")
            || lowered.contains("permission denied")
    }
}

// MARK: - Root view  // [T-device-packages]

/// The "Packages" screen. Push it inside an existing navigation stack, or pass
/// `embedsInNavigation: true` when presenting it as a sheet (adds its own stack
/// and a Done button).
struct DevicePackagesView: View {
    private enum Tab: Hashable {
        case installed, repositories
    }

    private let embedsInNavigation: Bool

    @StateObject private var store = DevicePackagesStore()
    @StateObject private var operation = DevicePackageOperation()
    @ObservedObject private var deviceEnvironment = DeviceEnvironmentObserver.shared
    @State private var tab: Tab = .installed
    @State private var installedFilter = ""
    @State private var repoQuery = ""
    @Environment(\.presentationMode) private var presentationMode

    init(embedsInNavigation: Bool = false) {
        self.embedsInNavigation = embedsInNavigation
    }

    var body: some View {
        if embedsInNavigation {
            CompatNavigationStack {
                screen
            }
        } else {
            screen
        }
    }

    private var screen: some View {
        mainContent
            .navigationTitle(AppLocalized("Packages"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if embedsInNavigation {
                        Button(AppLocalized("Done")) {
                            presentationMode.wrappedValue.dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if store.availability == .available {
                        Menu {
                            Button(action: { store.loadInstalled() }) {
                                Label(AppLocalized("Reload Installed"), systemImage: CompatSymbol.resolve("arrow.clockwise"))
                            }
                            Button(action: { operation.request(.updateSources) }) {
                                Label(AppLocalized("Update Sources"), systemImage: CompatSymbol.resolve("arrow.triangle.2.circlepath"))
                            }
                            .disabled(operation.isBusy)
                        } label: {
                            Image(systemName: CompatSymbol.resolve("ellipsis.circle"))
                        }
                    }
                }
            }
            .onAppear {
                let store = self.store
                operation.onComplete = { store.loadInstalled() }
                store.start()
            }
            .onChange(of: deviceEnvironment.info.supportsDeviceShell) { _ in
                store.checkAvailability()
            }
            .modifier(DevicePackageOperationHost(operation: operation))
    }

    @ViewBuilder
    private var mainContent: some View {
        switch store.availability {
        case .checking:
            VStack(spacing: 12) {
                Spacer()
                ProgressView()
                Text(AppLocalized("Checking the device shell…"))
                    .foregroundColor(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        case .noDeviceShell:
            unavailableView(AppLocalized("Package management runs dpkg and apt in the device's own shell, which is only available when Minis is installed on a jailbroken device. This install runs in the normal app sandbox."))
        case .noShellBinary:
            unavailableView(AppLocalized("This device has no shell binary (for example a TrollStore install without a jailbreak), so package commands cannot run."))
        case .noPackageManager:
            unavailableView(AppLocalized("dpkg and apt were not found on this device. Package management needs a jailbreak bootstrap that ships the Debian package manager."))
        case .available:
            VStack(spacing: 0) {
                Picker(AppLocalized("View"), selection: $tab) {
                    Text(AppLocalized("Installed")).tag(Tab.installed)
                    Text(AppLocalized("Repositories")).tag(Tab.repositories)
                }
                .pickerStyle(SegmentedPickerStyle())
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                if tab == .installed {
                    installedList
                } else {
                    repositoryList
                }
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        }
    }

    private func unavailableView(_ message: String) -> some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Label(AppLocalized("Device Shell Unavailable"), systemImage: CompatSymbol.resolve("shippingbox"))
                        .font(.headline)
                    Text(message)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 6)
            }
            Section {
                Button(AppLocalized("Check Again")) {
                    store.checkAvailability()
                }
            }
        }
        .compatInsetGroupedList()
    }

    // MARK: Installed

    private var filteredInstalled: [DevicePackage] {
        let query = installedFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.installed }
        return store.installed.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.summary.localizedCaseInsensitiveContains(query)
        }
    }

    private var installedList: some View {
        let packages = filteredInstalled
        return List {
            DevicePackageOperationBanner(operation: operation)

            Section {
                HStack {
                    Image(systemName: CompatSymbol.resolve("magnifyingglass"))
                        .foregroundColor(.secondary)
                    TextField(AppLocalized("Filter installed packages"), text: $installedFilter)
                        .compat14TextInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }

            if store.isLoadingInstalled && store.installed.isEmpty {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(AppLocalized("Loading installed packages…"))
                            .foregroundColor(.secondary)
                    }
                }
            } else if let error = store.installedError, store.installed.isEmpty {
                Section {
                    Text(error)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.red)
                    Button(AppLocalized("Try Again")) { store.loadInstalled() }
                }
            } else {
                Section(header: Text(AppLocalized("Installed (\(packages.count))"))) {
                    if packages.isEmpty {
                        Text(AppLocalized("No matching packages."))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(packages) { package in
                            NavigationLink {
                                DevicePackageDetailView(name: package.name, store: store)
                            } label: {
                                packageRow(name: package.name, version: package.version, summary: package.summary, installed: false)
                            }
                        }
                    }
                }
            }
        }
        .compatInsetGroupedList()
    }

    // MARK: Repositories

    private var trimmedRepoQuery: String {
        repoQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var repositoryList: some View {
        List {
            DevicePackageOperationBanner(operation: operation)

            Section(header: Text(AppLocalized("Search Repositories"))) {
                HStack {
                    TextField(AppLocalized("Package name or keyword"), text: $repoQuery)
                        .compat14TextInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .compat14SubmitLabel(.search)
                        .compat14OnSubmit { store.search(repoQuery) }
                    if store.isSearching {
                        ProgressView()
                    } else {
                        Button(action: { store.search(repoQuery) }) {
                            Image(systemName: CompatSymbol.resolve("magnifyingglass"))
                        }
                        .buttonStyle(BorderlessButtonStyle())
                        .disabled(trimmedRepoQuery.isEmpty)
                    }
                }
            }

            if let error = store.searchError {
                Section {
                    Text(error)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.red)
                }
            } else if let query = store.lastSearchedQuery, !store.isSearching {
                Section(header: Text(AppLocalized("Results for “\(query)” (\(store.searchResults.count))"))) {
                    if store.searchResults.isEmpty {
                        Text(AppLocalized("No packages found. Try Update Sources if your repositories are out of date."))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(store.searchResults) { package in
                            NavigationLink {
                                DevicePackageDetailView(name: package.name, store: store)
                            } label: {
                                packageRow(name: package.name,
                                           version: nil,
                                           summary: package.summary,
                                           installed: store.installedNames.contains(package.name))
                            }
                        }
                        if store.searchResults.count >= DevicePackagesStore.maxSearchResults {
                            Text(AppLocalized("Only the first \(DevicePackagesStore.maxSearchResults) results are shown. Refine the search."))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
        .compatInsetGroupedList()
    }

    private func packageRow(name: String, version: String?, summary: String, installed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(name)
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(1)
                if installed {
                    Image(systemName: CompatSymbol.resolve("checkmark.circle.fill"))
                        .font(.caption)
                        .foregroundColor(.green)
                }
                Spacer()
                if let version = version {
                    Text(version)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            if !summary.isEmpty {
                Text(summary)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Package detail  // [T-device-packages]

final class DevicePackageDetailModel: ObservableObject {
    let name: String

    @Published private(set) var isLoading = false
    @Published private(set) var hasLoaded = false
    @Published private(set) var installedVersion: String?
    @Published private(set) var candidateVersion: String?
    @Published private(set) var fields: [DevicePackageField] = []
    @Published private(set) var displayName: String?
    @Published private(set) var summary = ""
    @Published private(set) var longDescription = ""
    @Published private(set) var isEssential = false
    @Published private(set) var errorText: String?

    private var generation = 0
    private static let marker = "@@MINIS-DEVICE-PACKAGES@@"

    /// Fields shown in the Details section, in this order, when present.
    private static let shownKeys = [
        "Version", "Section", "Architecture", "Maintainer", "Author",
        "Depends", "Pre-Depends", "Recommends", "Conflicts", "Breaks", "Replaces",
        "Installed-Size", "Size", "Homepage", "Depiction",
    ]

    init(name: String) {
        self.name = name
    }

    var isInstalled: Bool { installedVersion != nil }

    func load() {
        guard DevicePackageShell.isValidPackageName(name) else {
            errorText = AppLocalized("This package name contains characters Minis will not pass to apt.")
            hasLoaded = true
            return
        }
        generation += 1
        let current = generation
        isLoading = true
        let quoted = DeviceShellExecutor.shellQuote(name)
        let marker = DevicePackageDetailModel.marker
        let command = "dpkg-query -W -f='${Status}\\t${Version}\\n' " + quoted + " 2>/dev/null; "
            + "echo '" + marker + "'; "
            + "apt-cache show --no-all-versions " + quoted + " 2>/dev/null; "
            + "echo '" + marker + "'; "
            + "dpkg-query -s " + quoted + " 2>/dev/null"
        DevicePackageShell.run(command, timeout: 60, handle: DeviceShellProcessHandle(), completion: { [weak self] result in
            guard let self = self, self.generation == current else { return }
            self.isLoading = false
            self.hasLoaded = true
            self.apply(result)
        })
    }

    private func apply(_ result: DeviceShellExecutor.Result) {
        let parts = result.output.components(separatedBy: DevicePackageDetailModel.marker + "\n")
        let statusPart = parts.count > 0 ? parts[0] : ""
        let repoPart = parts.count > 1 ? parts[1] : ""
        let localPart = parts.count > 2 ? parts[2] : ""

        // 1. Installed state.
        var installed: String?
        for line in statusPart.components(separatedBy: "\n") {
            let columns = line.components(separatedBy: "\t")
            guard columns.count >= 2 else { continue }
            if DevicePackageShell.isInstalledStatus(columns[0].trimmingCharacters(in: .whitespaces)) {
                installed = columns[1].trimmingCharacters(in: .whitespaces)
                break
            }
        }
        installedVersion = installed

        // 2. Repository candidate, else the local dpkg record.
        let repoFields = DevicePackageShell.parseStanza(repoPart)
        let localFields = DevicePackageShell.parseStanza(localPart)
        candidateVersion = repoFields.first(where: { $0.key == "Version" })?.value
        let source = repoFields.isEmpty ? localFields : repoFields

        guard !source.isEmpty else {
            fields = []
            summary = ""
            longDescription = ""
            displayName = nil
            isEssential = false
            errorText = result.timedOut
                ? AppLocalized("Loading the package timed out.")
                : AppLocalized("No information found for this package. It may not be installed or available from your repositories.")
            return
        }
        errorText = nil

        var lookup: [String: String] = [:]
        for field in source where lookup[field.key] == nil {
            lookup[field.key] = field.value
        }
        var shown: [DevicePackageField] = []
        for key in DevicePackageDetailModel.shownKeys {
            if let value = lookup[key], !value.isEmpty {
                shown.append(DevicePackageField(id: shown.count, key: key, value: value))
            }
        }
        fields = shown
        displayName = lookup["Name"]
        isEssential = lookup["Essential"]?.lowercased() == "yes"

        let description = lookup["Description"] ?? ""
        if let newline = description.firstIndex(of: "\n") {
            summary = String(description[..<newline])
            longDescription = String(description[description.index(after: newline)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            summary = description
            longDescription = ""
        }
    }
}

struct DevicePackageDetailView: View {
    @ObservedObject var store: DevicePackagesStore
    @StateObject private var model: DevicePackageDetailModel
    @StateObject private var operation = DevicePackageOperation()

    init(name: String, store: DevicePackagesStore) {
        self.store = store
        _model = StateObject(wrappedValue: DevicePackageDetailModel(name: name))
    }

    var body: some View {
        List {
            DevicePackageOperationBanner(operation: operation)

            if !model.hasLoaded {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(AppLocalized("Loading package…"))
                            .foregroundColor(.secondary)
                    }
                }
            } else {
                headerSection

                if let error = model.errorText {
                    Section {
                        Text(error)
                            .foregroundColor(.secondary)
                    }
                }

                if !model.fields.isEmpty {
                    Section(header: Text(AppLocalized("Details"))) {
                        ForEach(model.fields) { field in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(field.key)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Text(field.value)
                                    .font(.subheadline)
                                    .compatTextSelection(.enabled)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                if !model.longDescription.isEmpty {
                    Section(header: Text(AppLocalized("Description"))) {
                        Text(model.longDescription)
                            .font(.subheadline)
                            .compatTextSelection(.enabled)
                    }
                }

                if model.isInstalled {
                    Section {
                        NavigationLink {
                            DevicePackageFilesView(name: model.name)
                        } label: {
                            Label(AppLocalized("Installed Files"), systemImage: CompatSymbol.resolve("folder"))
                        }
                    }
                }

                actionsSection
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(model.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(operation.isBusy)
        .onAppear {
            let model = self.model
            let store = self.store
            operation.onComplete = {
                model.load()
                store.loadInstalled()
            }
            if !model.hasLoaded && !model.isLoading {
                model.load()
            }
        }
        .modifier(DevicePackageOperationHost(operation: operation))
    }

    private var headerSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.displayName ?? model.name)
                    .font(.headline)
                if model.displayName != nil {
                    Text(model.name)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                if !model.summary.isEmpty {
                    Text(model.summary)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                HStack(spacing: 6) {
                    Image(systemName: CompatSymbol.resolve(model.isInstalled ? "checkmark.circle.fill" : "circle"))
                        .foregroundColor(model.isInstalled ? .green : .secondary)
                    Text(installStateText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var installStateText: String {
        if let installed = model.installedVersion {
            return AppLocalized("Installed: \(installed)")
        }
        if let candidate = model.candidateVersion {
            return AppLocalized("Not installed · Available: \(candidate)")
        }
        return AppLocalized("Not installed")
    }

    @ViewBuilder
    private var actionsSection: some View {
        Section(header: Text(AppLocalized("Actions"))) {
            if model.isInstalled {
                if let candidate = model.candidateVersion, candidate != model.installedVersion {
                    Button(action: { operation.request(.install(model.name)) }) {
                        Label(AppLocalized("Install Version \(candidate)"), systemImage: CompatSymbol.resolve("arrow.down.circle"))
                    }
                    .disabled(operation.isBusy)
                }
                Button(action: { operation.request(.remove(model.name)) }) {
                    Label(AppLocalized("Remove"), systemImage: CompatSymbol.resolve("trash"))
                        .foregroundColor(model.isEssential ? .secondary : .red)
                }
                .disabled(operation.isBusy || model.isEssential)
                if model.isEssential {
                    Text(AppLocalized("This is an essential package. Minis does not remove essential packages."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } else {
                Button(action: { operation.request(.install(model.name)) }) {
                    Label(AppLocalized("Install"), systemImage: CompatSymbol.resolve("arrow.down.circle"))
                }
                .disabled(operation.isBusy || model.candidateVersion == nil)
                if model.candidateVersion == nil {
                    Text(AppLocalized("This package is not available from your repositories. Try Update Sources."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }
}

// MARK: - Installed files (`dpkg -L`)  // [T-device-packages]

final class DevicePackageFilesModel: ObservableObject {
    let name: String
    @Published private(set) var files: [String] = []
    @Published private(set) var isLoading = false
    @Published private(set) var hasLoaded = false
    @Published private(set) var errorText: String?

    init(name: String) {
        self.name = name
    }

    func load() {
        guard !isLoading else { return }
        guard DevicePackageShell.isValidPackageName(name) else {
            errorText = AppLocalized("This package name contains characters Minis will not pass to apt.")
            hasLoaded = true
            return
        }
        isLoading = true
        let command = "dpkg -L " + DeviceShellExecutor.shellQuote(name)
        DevicePackageShell.run(command, timeout: 60, handle: DeviceShellProcessHandle(), completion: { [weak self] result in
            guard let self = self else { return }
            self.isLoading = false
            self.hasLoaded = true
            let lines = result.output.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0 != "/." }
            if result.exitCode != 0 || result.timedOut {
                let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                self.errorText = output.isEmpty
                    ? AppLocalized("dpkg -L failed with exit code \(result.exitCode).")
                    : output
                self.files = []
            } else {
                self.errorText = nil
                self.files = lines
            }
        })
    }
}

struct DevicePackageFilesView: View {
    @StateObject private var model: DevicePackageFilesModel
    @State private var filter = ""

    private static let maxShown = 3000

    init(name: String) {
        _model = StateObject(wrappedValue: DevicePackageFilesModel(name: name))
    }

    private var filtered: [String] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.files }
        return model.files.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        let matches = filtered
        let shown = Array(matches.prefix(DevicePackageFilesView.maxShown))
        return List {
            Section {
                HStack {
                    Image(systemName: CompatSymbol.resolve("magnifyingglass"))
                        .foregroundColor(.secondary)
                    TextField(AppLocalized("Filter files"), text: $filter)
                        .compat14TextInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }

            if !model.hasLoaded {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(AppLocalized("Loading files…"))
                            .foregroundColor(.secondary)
                    }
                }
            } else if let error = model.errorText {
                Section {
                    Text(error)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.red)
                }
            } else {
                Section(header: Text(AppLocalized("Files (\(matches.count))"))) {
                    if shown.isEmpty {
                        Text(AppLocalized("No matching files."))
                            .foregroundColor(.secondary)
                    }
                    ForEach(Array(shown.enumerated()), id: \.offset) { item in
                        Text(item.element)
                            .font(.system(.caption, design: .monospaced))
                            .compatTextSelection(.enabled)
                    }
                    if matches.count > shown.count {
                        Text(AppLocalized("Showing the first \(shown.count) of \(matches.count) files."))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(AppLocalized("Installed Files"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !model.hasLoaded { model.load() }
        }
    }
}
