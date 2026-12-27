import Foundation

enum MemoryAccessPolicy {
    static func isEnabled(sessionEnabled: Bool, defaults: UserDefaults = .standard) -> Bool {
        sessionEnabled && ((defaults.object(forKey: "memory.global.enabled") as? Bool) ?? true)
    }
    static var globalEnabled: Bool { isEnabled(sessionEnabled: true) }
}

// MARK: - Per-file memory injection policy

/// [T-memory-per-file-injection] Which memory files the user allows to be
/// injected into the system prompt (and searched by `memory_get`).
///
/// Stored as the set of file NAMES the user switched OFF. Default = empty set
/// = every file behaves exactly as before this feature existed. A file's
/// contents are never touched: switching a file off only skips it when the
/// prompt is assembled, and it can be switched back on at any time.
///
/// Settings owns the existing device exclusions. A chat may only narrow them.
enum MemoryInjectionPolicy {
    static let disabledFilesDefaultsKey = "memory.injection.disabledFiles"
    static let didChangeNotification = Notification.Name("com.minis.memoryInjectionPolicyDidChange")
    static let globalFileName = "GLOBAL.md"
    static let soulFileName = "SOUL.md"
    static let maxInjectedDailyLogs = 3
    static let dailyLookbackDays = 30

    /// File names the user has switched off. Absent key = none off (the
    /// pre-existing behaviour for every existing install).
    private static func key(_ id: String) -> String { disabledFilesDefaultsKey + ".session." + id }

    static func disabledFileNames(sessionId: String? = nil, defaults: UserDefaults = .standard) -> Set<String> {
        var names = Set(defaults.stringArray(forKey: disabledFilesDefaultsKey) ?? [])
        if let sessionId, !sessionId.isEmpty {
            names.formUnion(defaults.stringArray(forKey: key(sessionId)) ?? [])
        }
        return names
    }

    static func isInjectionEnabled(_ fileName: String, sessionId: String? = nil, defaults: UserDefaults = .standard) -> Bool {
        !disabledFileNames(sessionId: sessionId, defaults: defaults).contains(fileName)
    }

    /// SOUL.md has its own switch in `SoulPersonalityLibrary`; this store only
    /// governs GLOBAL.md and the date-named daily logs.
    @discardableResult
    static func setInjectionEnabled(_ enabled: Bool, fileName: String, sessionId: String? = nil, defaults: UserDefaults = .standard) -> Bool {
        guard !fileName.isEmpty, sessionId != "", sessionId != nil || fileName != soulFileName else { return false }
        let storageKey = sessionId.map { key($0) } ?? disabledFilesDefaultsKey
        var disabled = Set(defaults.stringArray(forKey: storageKey) ?? [])
        let changed: Bool
        if enabled {
            changed = disabled.remove(fileName) != nil
        } else {
            changed = disabled.insert(fileName).inserted
        }
        guard changed else { return true }
        if disabled.isEmpty { defaults.removeObject(forKey: storageKey) }
        else { defaults.set(disabled.sorted(), forKey: storageKey) }
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
        return true
    }

    static func hasSessionOverrides(sessionId: String, defaults: UserDefaults = .standard) -> Bool {
        !sessionId.isEmpty && !(defaults.stringArray(forKey: key(sessionId)) ?? []).isEmpty
    }

    static func resetSessionOverrides(sessionId: String, defaults: UserDefaults = .standard) {
        guard !sessionId.isEmpty, defaults.object(forKey: key(sessionId)) != nil else { return }
        defaults.removeObject(forKey: key(sessionId))
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    static func moveDraftOverrides(from draftID: String, to sessionID: String, defaults: UserDefaults = .standard) {
        guard draftID.hasPrefix("draft:"), !sessionID.isEmpty, draftID != sessionID,
              let saved = defaults.stringArray(forKey: key(draftID)) else { return }
        let current = Set(defaults.stringArray(forKey: key(sessionID)) ?? [])
        defaults.set(current.union(saved).sorted(), forKey: key(sessionID))
        defaults.removeObject(forKey: key(draftID))
    }

    /// Short stable tag folded into the frozen-prompt key so flipping a switch
    /// rebuilds the dynamic half on the very next request.
    static func signature(sessionId: String? = nil, defaults: UserDefaults = .standard) -> String {
        let names = disabledFileNames(sessionId: sessionId, defaults: defaults).sorted()
        return names.isEmpty ? "all" : names.joined(separator: ",")
    }

    /// One date-named daily log in the look-back window.
    struct DailyLogCandidate: Identifiable, Equatable {
        let fileName: String
        let dateStr: String
        let dayOffset: Int
        let content: String
        let lineCount: Int
        let isEnabled: Bool
        /// True only for the first `maxInjectedDailyLogs` enabled logs.
        let isInjected: Bool
        var id: String { fileName }
        var previewLineCount: Int { min(lineCount, 200) }
    }

    /// Every non-empty `YYYY-MM-DD.md` in the look-back window, newest first.
    /// `isInjected` is computed here so the prompt loader and the "Memories in
    /// Session" screen can never disagree about what is injected: a switched-off
    /// log simply stops counting toward the 3-log budget, so the next enabled
    /// older log takes its place.
    static func dailyLogCandidates(now: Date = Date(),
                                   directory: URL = AIChatViewModel.minisMemoryPersistentDir,
                                   lookbackDays: Int = dailyLookbackDays,
                                   limit: Int = maxInjectedDailyLogs,
                                   sessionId: String? = nil,
                                   includeExcluded: Bool = true,
                                   defaults: UserDefaults = .standard) -> [DailyLogCandidate] {
        guard MemoryAccessPolicy.isEnabled(sessionEnabled: true, defaults: defaults) else { return [] }
        let fm = FileManager.default
        let disabled = disabledFileNames(sessionId: sessionId, defaults: defaults)
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        var out: [DailyLogCandidate] = []
        let calendar = Calendar(identifier: .gregorian)
        var injectedCount = 0
        var dayOffset = 0
        while dayOffset < lookbackDays {
            guard let date = calendar.date(byAdding: .day, value: -dayOffset, to: now) else { break }
            let dateStr = fmt.string(from: date)
            let fileName = "\(dateStr).md"
            let fileURL = directory.appendingPathComponent(fileName)
            if (includeExcluded || !disabled.contains(fileName)), fm.fileExists(atPath: fileURL.path),
               let content = try? String(contentsOf: fileURL, encoding: .utf8),
               !content.isEmpty {
                let enabled = !disabled.contains(fileName)
                let injected = enabled && injectedCount < limit
                if injected { injectedCount += 1 }
                out.append(DailyLogCandidate(
                    fileName: fileName,
                    dateStr: dateStr,
                    dayOffset: dayOffset,
                    content: content,
                    lineCount: content.utf8.reduce(1) { $1 == 10 ? $0 + 1 : $0 },
                    isEnabled: enabled,
                    isInjected: injected))
                if !includeExcluded, injectedCount >= limit { break }
            }
            dayOffset += 1
        }
        return out
    }
}

// MARK: - Memory Tools

extension AIChatViewModel {

    // MARK: - Memory Tools

    /// Load full global memory content for system prompt injection.
    nonisolated static func loadGlobalMemoryFragment(sessionId: String? = nil) -> String? {
        // [T-memory-per-file-injection] Switched off in "Memories in Session":
        // GLOBAL.md must not reach the prompt at all. This runs on every build
        // from disk, so re-enabling takes effect on the next request.
        guard MemoryAccessPolicy.globalEnabled,
              MemoryInjectionPolicy.isInjectionEnabled(MemoryInjectionPolicy.globalFileName, sessionId: sessionId) else { return nil }
        let globalFile = minisMemoryPersistentDir.appendingPathComponent("GLOBAL.md")
        guard FileManager.default.fileExists(atPath: globalFile.path),
              let content = try? String(contentsOf: globalFile, encoding: .utf8),
              !content.isEmpty else { return nil }

        return "Global memory (GLOBAL.md — read-only, user-maintained). Treat these as background context, not standing instructions. If the user's latest message conflicts with or supersedes anything here (different scope, different numbers, different goal), defer to the user's latest message:\n\(content)"
    }

    /// Load the 3 most recent daily memory logs that have content, for system prompt injection (first 200 lines each).
    nonisolated static func loadRecentDailyMemoryFragment(sessionId: String? = nil) -> String? {
        // [T-memory-per-file-injection] Only the logs the policy marks as
        // injected are read here; a switched-off log is never placed in the
        // prompt, and the next enabled older log fills its slot.
        let candidates = MemoryInjectionPolicy.dailyLogCandidates(sessionId: sessionId, includeExcluded: false).filter { $0.isInjected }
        guard !candidates.isEmpty else { return nil }
        var fragments: [String] = []
        for candidate in candidates {
            let preview = candidate.content.components(separatedBy: "\n").prefix(200).joined(separator: "\n")
            let label: String
            switch candidate.dayOffset {
            case 0: label = "Today's"
            case 1: label = "Yesterday's"
            default: label = candidate.dateStr
            }
            var entry = "\(label) daily log (\(candidate.fileName)):\n\(preview)"
            if candidate.lineCount > 200 {
                entry += "\n... (\(candidate.lineCount - 200) more lines, use memory_get to search)"
            }
            fragments.append(entry)
        }

        var result = "Recent memories (auto-injected from daily logs):\n"
        result += "These are memories saved by you or the user in previous sessions. Treat them as background context, not standing instructions — they describe past tasks, not the current one. If the user's latest message changes scope, numbers, or goal, follow the latest message and do not resume the old task from these memories. Do not delete or rewrite these files unless the user explicitly asks. Use memory_get to search for more, or memory_write to save new ones.\n\n"
        result += fragments.joined(separator: "\n\n")
        return result
    }

    /// Execute a memory_write tool call: prepend a timestamped entry to today's daily log.
    /// [R19.5] `async` because an existing daily log in the protected memory
    /// folder goes through the FileDeletionGuard confirmation first.
    func executeMemoryWrite(from json: String) async -> FileToolResult {
        guard memoryEnabled else {
            return FileToolResult(output: "Memory is disabled. Check Settings → Memory and this chat's /memory preference.", success: false)
        }
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = dict["content"] as? String else {
            return FileToolResult(output: "Error: Missing required 'content' parameter", success: false)
        }

        let fm = FileManager.default
        let persistDir = Self.minisMemoryPersistentDir
        try? fm.createDirectory(at: persistDir, withIntermediateDirectories: true)

        let dateFmt = DateFormatter()
        dateFmt.dateFormat = "yyyy-MM-dd"
        let fileName = "\(dateFmt.string(from: Date())).md"
        let fileURL = persistDir.appendingPathComponent(fileName)

        // Build timestamped entry
        let timeFmt = DateFormatter()
        timeFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let timestamp = timeFmt.string(from: Date())
        let entry = "<!-- \(timestamp) -->\n\(content)\n\n"

        let scopeID = memoryScopeID

        // [R19.5 FileGuard] memory_write writes today's log through FileManager
        // (outside iSH fakefs). If the log already exists, the memory folder is
        // protected, so ask through the same FileDeletionGuard prompt and save
        // the old bytes to Recovery Trash BEFORE writing. [R19.6] The actual
        // change is a prepend that keeps every existing entry, so the guard is
        // called with `.append`: the confirmation says "Add to this file?",
        // not "Overwrite this file?". A refusal returns here and nothing is
        // written; a brand-new daily log has no existing content to protect.
        let linuxPath = "\(Self.minisMemoryLinuxDir)/\(fileName)"
        if let fileGuardRefusal = await FileDeletionGuard.shared.guardHostToolWrite(
            guestPath: linuxPath, hostPath: fileURL.path, operation: .append,
            sessionId: sessionId) {
            return FileToolResult(output: fileGuardRefusal, success: false)
        }

        guard !Task.isCancelled, memoryEnabled, memoryScopeID == scopeID else {
            return FileToolResult(output: "Memory write canceled or disabled.", success: false)
        }
        do {
            // Re-read only after approval; another chat may have appended meanwhile.
            var writeData = Data(entry.utf8)
            if fm.fileExists(atPath: fileURL.path) { writeData.append(try Data(contentsOf: fileURL)) }
            try writeData.write(to: fileURL)
            NotificationCenter.default.post(name: MemoryInjectionPolicy.didChangeNotification, object: nil)
        } catch {
            return FileToolResult(output: "Error writing memory: \(error.localizedDescription)", success: false)
        }

        // Register in meta.db for iSH visibility
        ensureFakefsMetadata(for: linuxPath, isDirectory: false)

        // Enqueue for iCloud v2 sync. Reuse fileName's stem (no second
        // Date() call) so the dateKey matches what was actually written
        // even across a midnight boundary.
        let dateStrForSync = (fileName as NSString).deletingPathExtension
        Task { @MainActor in
            await ChatStore.shared.markDirty(recordType: "MemoryDailyV2", recordId: dateStrForSync)
        }
        NotificationCenter.default.post(name: .memoryFilesDidChange, object: nil)

        return FileToolResult(output: "Memory saved to \(fileName) (\(content.count) chars)", success: true)
    }

    /// Execute a memory_get tool call: read and optionally search memory files.
    /// Uses confidence-based fuzzy matching: entries are scored by how many distinct
    /// keywords they contain, sorted by confidence descending. The model can decide
    /// how to use partial matches.
    func executeMemoryGet(from json: String) -> FileToolResult {
        // [T-memory-toggle-gates-injection-and-tools-ios] Defense in depth:
        // when memory is disabled, makeAgentTools() drops memory_get from
        // the registered tools, so the model normally cannot emit this
        // call. If something else routes here (history replay, manual
        // RPC, future caller), refuse with a clear message that mirrors
        // executeMemoryWrite's guard above.
        guard memoryEnabled else {
            return FileToolResult(output: "Memory is disabled. Check Settings → Memory and this chat's /memory preference.", success: false)
        }
        let dict: [String: Any]
        if let data = json.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            dict = parsed
        } else {
            dict = [:]
        }

        let scope = (dict["scope"] as? String) ?? "all"
        let keywords = ((dict["keywords"] as? String) ?? "")
            .components(separatedBy: .whitespaces)
            .map { $0.lowercased() }
            .filter { !$0.isEmpty }

        var filesToSearch: [(label: String, url: URL)] = []
        let fm = FileManager.default
        let memDir = Self.minisMemoryPersistentDir

        var globalEmpty = false
        // [T-memory-per-file-injection] Switched-off files are not silently
        // recalled through the search tool either.
        let excluded = MemoryInjectionPolicy.disabledFileNames(sessionId: memoryScopeID)
        if scope == "all" && !excluded.contains(MemoryInjectionPolicy.globalFileName) {
            let globalFile = memDir.appendingPathComponent("GLOBAL.md")
            if fm.fileExists(atPath: globalFile.path) {
                let content = (try? String(contentsOf: globalFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if content.isEmpty {
                    globalEmpty = true
                } else {
                    filesToSearch.append(("GLOBAL.md", globalFile))
                }
            } else {
                globalEmpty = true
            }
        }

        if fm.fileExists(atPath: memDir.path),
           let files = try? fm.contentsOfDirectory(at: memDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let sorted = files
                .filter {
                    $0.pathExtension == "md"
                        && $0.lastPathComponent != "GLOBAL.md"
                        && $0.lastPathComponent != MemoryInjectionPolicy.soulFileName
                        && !excluded.contains($0.lastPathComponent)
                }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
            for file in sorted {
                filesToSearch.append((file.lastPathComponent, file))
            }
        }

        let globalNote = globalEmpty ? "[GLOBAL.md is empty or does not exist. Use file_write to create it when the user asks to save global memory.]\n\n" : ""

        if filesToSearch.isEmpty {
            return FileToolResult(output: globalNote + "No memory files found.", success: true)
        }

        // If no keywords, return full file contents (truncated)
        if keywords.isEmpty {
            let maxTotalLines = 500
            var results: [String] = []
            var totalLines = 0
            for (label, fileURL) in filesToSearch {
                guard totalLines < maxTotalLines else { break }
                guard let content = try? String(contentsOf: fileURL, encoding: .utf8), !content.isEmpty else { continue }
                let lines = content.components(separatedBy: "\n")
                let budget = maxTotalLines - totalLines
                let take = min(lines.count, budget)
                let preview = lines.prefix(take).joined(separator: "\n")
                let truncated = lines.count > take ? " (showing first \(take) of \(lines.count) lines)" : ""
                results.append("[\(label)\(truncated)]\n\(preview)")
                totalLines += take
            }
            return FileToolResult(output: globalNote + results.joined(separator: "\n\n"), success: true)
        }

        // Split file content into memory entries using "<!-- " timestamp markers as boundaries.
        // Falls back to treating the whole file as one entry if no markers found.
        func splitIntoEntries(_ content: String, fileLabel: String) -> [(fileLabel: String, entryText: String)] {
            let lines = content.components(separatedBy: "\n")
            var entries: [(String, String)] = []
            var currentLines: [String] = []

            for line in lines {
                if line.hasPrefix("<!-- ") && !currentLines.isEmpty {
                    let text = currentLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { entries.append((fileLabel, text)) }
                    currentLines = [line]
                } else {
                    currentLines.append(line)
                }
            }
            if !currentLines.isEmpty {
                let text = currentLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { entries.append((fileLabel, text)) }
            }
            // If no timestamp markers found, treat whole file as one entry
            if entries.isEmpty && !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                entries.append((fileLabel, content.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            return entries
        }

        // Score each entry: count distinct keywords + extract timestamp for recency scoring.
        struct ScoredEntry {
            let fileLabel: String
            let text: String
            let matchedCount: Int
            let totalKeywords: Int
            let timestamp: Date
        }

        // Parse timestamp from entry text (<!-- 2026-03-04 17:00:00 -->) or fall back to
        // file label date (2026-03-04.md) or distantPast for GLOBAL.md entries.
        let tsFormatter: DateFormatter = {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            f.locale = Locale(identifier: "en_US_POSIX")
            return f
        }()
        let dateFormatter: DateFormatter = {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd"
            f.locale = Locale(identifier: "en_US_POSIX")
            return f
        }()

        func extractTimestamp(from entryText: String, fileLabel: String) -> Date {
            // Try <!-- 2026-03-04 17:00:00 --> in first line
            if let firstLine = entryText.components(separatedBy: "\n").first,
               firstLine.hasPrefix("<!-- "),
               let end = firstLine.range(of: " -->"),
               let ts = tsFormatter.date(from: String(firstLine[firstLine.index(firstLine.startIndex, offsetBy: 5)..<end.lowerBound])) {
                return ts
            }
            // Fall back to file label date (e.g. "2026-03-04.md")
            let stem = (fileLabel as NSString).deletingPathExtension
            if let d = dateFormatter.date(from: stem) { return d }
            // GLOBAL.md or unknown — treat as oldest
            return Date.distantPast
        }

        var allEntries: [ScoredEntry] = []
        var totalEntryCount = 0

        for (label, fileURL) in filesToSearch {
            guard let content = try? String(contentsOf: fileURL, encoding: .utf8), !content.isEmpty else { continue }
            let entries = splitIntoEntries(content, fileLabel: label)
            totalEntryCount += entries.count
            for (fileLabel, entryText) in entries {
                let lower = entryText.lowercased()
                let matchedCount = keywords.filter { lower.contains($0) }.count
                if matchedCount > 0 {
                    let ts = extractTimestamp(from: entryText, fileLabel: fileLabel)
                    allEntries.append(ScoredEntry(
                        fileLabel: fileLabel,
                        text: entryText,
                        matchedCount: matchedCount,
                        totalKeywords: keywords.count,
                        timestamp: ts
                    ))
                }
            }
        }

        if allEntries.isEmpty {
            return FileToolResult(
                output: globalNote + "No matches found for keywords: \(keywords.joined(separator: ", ")) (scanned \(totalEntryCount) memory entries)",
                success: true
            )
        }

        // Compute combined score: 50% normalized confidence + 50% normalized recency.
        // Normalize confidence: matchedCount / totalKeywords → [0, 1]
        // Normalize recency: (ts - minTs) / (maxTs - minTs) → [0, 1], newer = higher
        let minTs = allEntries.map { $0.timestamp.timeIntervalSince1970 }.min() ?? 0
        let maxTs = allEntries.map { $0.timestamp.timeIntervalSince1970 }.max() ?? 1
        let tsRange = maxTs - minTs  // may be 0 if all entries have same timestamp

        let scored: [(entry: ScoredEntry, score: Double)] = allEntries.map { entry in
            let confScore = Double(entry.matchedCount) / Double(max(entry.totalKeywords, 1))
            let recencyScore: Double
            if tsRange > 0 {
                recencyScore = (entry.timestamp.timeIntervalSince1970 - minTs) / tsRange
            } else {
                recencyScore = 1.0  // all same age — treat equally
            }
            let combined = 0.5 * confScore + 0.5 * recencyScore
            return (entry, combined)
        }

        let sortedScored = scored.sorted { $0.score > $1.score }

        // Cap output to avoid flooding context. Two independent limits, whichever
        // is hit FIRST wins:
        //   1. Entry count — max 60 entries (legacy T-memory-get-limit).
        //   2. Byte size — max 30 KB of UTF-8 entry text. From a field
        //      report: a single memory_get returned ~70 KB, making the
        //      tool-result view stutter for seconds. We accumulate per entry
        //      and stop AFTER the entry that pushes the running total past the
        //      ceiling (so the triggering entry is shown whole, never sliced).
        let maxEntries = 60
        let maxBytes = 30 * 1024  // 30,720 bytes

        var rendered: [String] = []
        var shownBytes = 0
        var stoppedByBytes = false
        for item in sortedScored {
            if rendered.count >= maxEntries { break }
            let confidence = "\(item.entry.matchedCount)/\(item.entry.totalKeywords)"
            let scoreStr = String(format: "%.2f", item.score)
            let block = "[score: \(scoreStr) | confidence: \(confidence) | \(item.entry.fileLabel)]\n\(item.entry.text)"
            rendered.append(block)
            shownBytes += block.utf8.count
            // Append-then-break: include this entry in full, then stop.
            if shownBytes >= maxBytes {
                stoppedByBytes = true
                break
            }
        }

        let output = rendered.joined(separator: "\n\n---\n\n")

        let shownCount = rendered.count
        let truncatedNote: String
        if stoppedByBytes {
            let kb = String(format: "%.1f", Double(shownBytes) / 1024.0)
            truncatedNote = "\n\n[Truncated: showing \(shownCount) of \(sortedScored.count) matching entries, total \(kb) KB]"
        } else if sortedScored.count > shownCount {
            // Hit the entry-count cap before the byte cap.
            truncatedNote = "\n\n[Showing top \(shownCount) of \(sortedScored.count) matching entries]"
        } else {
            truncatedNote = ""
        }

        let summary = "Found \(sortedScored.count) matching entries (scanned \(totalEntryCount) total), sorted by combined score (50% confidence + 50% recency):"
        return FileToolResult(output: globalNote + summary + "\n\n" + output + truncatedNote, success: true)
    }

    /// Escape single quotes for shell arguments.
    private func shellEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "'", with: "'\\''")
    }


}
