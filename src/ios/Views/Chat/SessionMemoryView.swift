//
//  SessionMemoryView.swift
//  MinisApp
//
//  Shows all memory used in the current session: auto-injected + tool-recalled.
//

import SwiftUI

struct SessionMemoryView: View {
    @ObservedObject var vm: AIChatViewModel
    @AppStorage("memory.global.enabled") private var masterEnabled = true
    @Environment(\.presentationMode) private var presentationMode
    /// [T-memory-per-file-injection] Bumped whenever a per-file switch changes
    /// (here, in another view, or from a settings reset) so `autoInjected`
    /// re-reads the persisted policy and files.
    @State private var refreshToken = 0

    var body: some View {
        CompatNavigationStack {
            List {
                Section {
                    Toggle(AppLocalized("memory_session_enabled"), isOn: Binding(
                        get: { masterEnabled && vm.memoryEnabled },
                        set: { vm.setSessionMemoryEnabled($0) }
                    ))
                    .disabled(!masterEnabled || !vm.memoryPreferenceReady || vm.isHelper)
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(AppLocalized(masterEnabled ? "memory_session_scope" : "memory_global_off"))
                        // [T-memory-reset-link-footer] The reset used to be a
                        // full-width blue Button row above the explanation — a
                        // primary action visually louder than the switches it
                        // restores. It belongs with its explanation: small,
                        // secondary, still tappable (44pt hit target) and
                        // announced as a button to VoiceOver.
                        Button {
                            MemoryInjectionPolicy.resetSessionOverrides(sessionId: vm.memoryScopeID)
                            vm.resetFrozenDynamicPrompt()
                        } label: {
                            Text(AppLocalized("memory_session_reset"))
                                .font(.caption)
                                .foregroundColor(.accentColor)
                                .frame(minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(vm.isHelper)
                        .accessibilityAddTraits(.isButton)
                    }
                }
                // Section 1: Auto-injected memories
                Section {
                    ForEach(autoInjected, id: \.fileName) { item in
                        HStack(spacing: 8) {
                            NavigationLink {
                                MemoryContentView(title: item.name, content: item.content, fileURL: item.fileURL)
                            } label: {
                                row(name: item.name, detail: item.detail, icon: item.icon,
                                    dimmed: !item.hasContent ? false : !item.isInjected)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Toggle(AppLocalized("Inject into system prompt"), isOn: injectionBinding(for: item))
                                .labelsHidden()
                                .fixedSize()
                                .disabled(!item.hasContent || !deviceAllows(item))
                                .accessibilityLabel(Text(item.fileName))
                        }
                    }
                } header: {
                    Text(AppLocalized("Auto-injected"))
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(AppLocalized("Loaded into system prompt at the start of each agent turn."))
                        Text(AppLocalized("memory_session_files_footer"))
                        Text(AppLocalized("memory_session_soul_footer"))
                        Text(AppLocalized("Only the 3 most recent enabled daily logs are injected. Turning off SOUL.md stops its personality text; the assistant's name and response style still apply."))
                    }
                }

                // Section 2: Tool-recalled memories
                if !toolMemories.isEmpty {
                    Section {
                        ForEach(toolMemories) { item in
                            NavigationLink {
                                if item.isWrite {
                                    MemoryWriteDetailView(item: item)
                                } else {
                                    MemoryGetDetailView(item: item)
                                }
                            } label: {
                                row(name: item.title, detail: item.detail, icon: item.isWrite ? "square.and.pencil" : "magnifyingglass")
                            }
                        }
                    } header: {
                        Text(AppLocalized("Tool Activity"))
                    } footer: {
                        Text(AppLocalized("Memory reads and writes performed by the agent during this session."))
                    }
                }
            }
            .navigationTitle(LKey("Memories in Session"))
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { refreshToken &+= 1 }
            .onReceive(NotificationCenter.default.publisher(for: MemoryInjectionPolicy.didChangeNotification)) { _ in
                refreshToken &+= 1
            }
            .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in
                refreshToken &+= 1
            }
            .toolbar {
                ToolbarItem(placement: .compatTopBarTrailing) {
                    Button(AppLocalized("Done")) { presentationMode.wrappedValue.dismiss() }
                }
            }
        }
    }

    // MARK: - Row

    private func row(name: String, detail: String, icon: String, dimmed: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: CompatSymbol.resolve(icon))
                .foregroundColor(.pink)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.body)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .opacity(dimmed ? 0.5 : 1)
    }

    // MARK: - Auto-injected

    private enum AutoKind {
        case soul, global, daily
    }

    private struct AutoItem {
        let fileName: String
        let kind: AutoKind
        let name: String
        let detail: String
        let icon: String
        let content: String
        let fileURL: URL?
        let hasContent: Bool
        /// The user's switch for this file.
        let isEnabled: Bool
        /// True when the file will actually be in the next built prompt
        /// (enabled + non-empty +, for daily logs, inside the 3-log budget).
        let isInjected: Bool
    }

    private func deviceAllows(_ item: AutoItem) -> Bool {
        guard !vm.isHelper else { return false }
        switch item.kind {
        case .soul: return SoulPersonalityLibrary.primaryEnabledForPrompt()
        case .global, .daily: return masterEnabled && vm.memoryEnabled && MemoryInjectionPolicy.isInjectionEnabled(item.fileName)
        }
    }

    private func injectionBinding(for item: AutoItem) -> Binding<Bool> {
        let scopeID = vm.memoryScopeID
        return Binding(get: { item.isEnabled }, set: { on in
            guard vm.memoryScopeID == scopeID, deviceAllows(item) else { return }
            MemoryInjectionPolicy.setInjectionEnabled(on, fileName: item.fileName, sessionId: scopeID)
            vm.resetFrozenDynamicPrompt()
        })
    }

    private var autoInjected: [AutoItem] {
        _ = refreshToken
        var items: [AutoItem] = []
        let fm = FileManager.default
        let memDir = AIChatViewModel.minisMemoryPersistentDir
        let offDetail = AppLocalized("Off — not injected")
        let overLimitDetail = AppLocalized("On — over the 3-log limit, not injected")
        let emptyDetail = AppLocalized("Empty")

        // SOUL.md — listed first because it's the identity/personality
        // layer that SystemPromptBuilder.identitySection() injects at
        // the very top of every turn's system prompt. The Memory Sheet
        // previously only surfaced GLOBAL.md + daily logs, so users had
        // no way to confirm SOUL.md was reaching the model.
        let soulURL = memDir.appendingPathComponent("SOUL.md")
        let soulEnabled = vm.sessionSoulEnabled && SoulPersonalityLibrary.primaryEnabledForPrompt()
        if fm.fileExists(atPath: soulURL.path),
           let content = try? String(contentsOf: soulURL, encoding: .utf8),
           !content.isEmpty {
            let lineCount = content.components(separatedBy: "\n").count
            items.append(AutoItem(
                fileName: MemoryInjectionPolicy.soulFileName,
                kind: .soul,
                name: "SOUL.md",
                detail: soulEnabled
                    ? String(format: AppLocalized("%lld lines (full)"), Int64(lineCount))
                    : offDetail,
                icon: "person.fill",
                content: content,
                fileURL: soulURL,
                hasContent: true,
                isEnabled: soulEnabled,
                isInjected: soulEnabled
            ))
        } else {
            items.append(AutoItem(
                fileName: MemoryInjectionPolicy.soulFileName,
                kind: .soul,
                name: "SOUL.md", detail: emptyDetail, icon: "person", content: AppLocalized("(empty)"), fileURL: soulURL,
                hasContent: false, isEnabled: soulEnabled, isInjected: false))
        }

        // GLOBAL.md
        guard masterEnabled, vm.memoryEnabled else { return items }
        let globalURL = memDir.appendingPathComponent("GLOBAL.md")
        let globalEnabled = MemoryInjectionPolicy.isInjectionEnabled(MemoryInjectionPolicy.globalFileName, sessionId: vm.memoryScopeID)
        if fm.fileExists(atPath: globalURL.path),
           let content = try? String(contentsOf: globalURL, encoding: .utf8),
           !content.isEmpty {
            let lineCount = content.components(separatedBy: "\n").count
            items.append(AutoItem(
                fileName: MemoryInjectionPolicy.globalFileName,
                kind: .global,
                name: "GLOBAL.md",
                detail: globalEnabled
                    ? String(format: AppLocalized("%lld lines (full)"), Int64(lineCount))
                    : offDetail,
                icon: "star.fill",
                content: content,
                fileURL: globalURL,
                hasContent: true,
                isEnabled: globalEnabled,
                isInjected: globalEnabled
            ))
        } else {
            items.append(AutoItem(
                fileName: MemoryInjectionPolicy.globalFileName,
                kind: .global,
                name: "GLOBAL.md", detail: emptyDetail, icon: "star", content: AppLocalized("(empty)"), fileURL: globalURL,
                hasContent: false, isEnabled: globalEnabled, isInjected: false))
        }

        // [T-memory-per-file-injection] Every daily log in the look-back window
        // is listed, including switched-off ones (so they can be turned back
        // on). `isInjected` comes from the same policy the prompt loader uses:
        // the first 3 ENABLED logs are injected, the rest are visible but
        // marked as over the limit.
        for candidate in MemoryInjectionPolicy.dailyLogCandidates(sessionId: vm.memoryScopeID) {
            let detail: String
            if !candidate.isEnabled {
                detail = offDetail
            } else if !candidate.isInjected {
                detail = overLimitDetail
            } else if candidate.lineCount > 200 {
                detail = String(format: AppLocalized("%lld/%lld lines injected"),
                                Int64(candidate.previewLineCount), Int64(candidate.lineCount))
            } else {
                detail = String(format: AppLocalized("%lld lines (full)"), Int64(candidate.lineCount))
            }
            let label: String
            switch candidate.dayOffset {
            case 0: label = AppLocalized("Today")
            case 1: label = AppLocalized("Yesterday")
            // [T-memory-row-date-double] The daily rows used to read
            // "2026-12-26 — 2026-12-26.md": the label repeated the date that
            // the filename already carries. Keep one occurrence — the
            // localized day label when there is one, otherwise the filename
            // itself — and always give the whole row one VoiceOver sentence.
            default: label = ""
            }
            let rowName = label.isEmpty
                ? candidate.fileName
                : "\(label) — \(candidate.fileName)"
            items.append(AutoItem(
                fileName: candidate.fileName,
                kind: .daily,
                name: rowName,
                detail: detail,
                icon: "calendar",
                content: candidate.content,
                fileURL: memDir.appendingPathComponent(candidate.fileName),
                hasContent: true,
                isEnabled: candidate.isEnabled,
                isInjected: candidate.isInjected
            ))
        }

        return items
    }

    // MARK: - Tool memories

    struct ToolMemoryItem: Identifiable {
        let id = UUID()
        let title: String
        let detail: String
        /// The tool result output (what the tool returned to the agent).
        let content: String
        let isWrite: Bool
        /// The original content written by memory_write, parsed from toolInputArgs.
        let writtenContent: String?
        /// Keywords used for memory_get search.
        let keywords: String?
    }

    private var toolMemories: [ToolMemoryItem] {
        var items: [ToolMemoryItem] = []
        for message in vm.messages {
            for block in message.blocks {
                guard case .memoryTool(let action) = block.kind else { continue }
                let isWrite = action == "memory_write"
                let summary = block.toolSummary ?? action

                var writtenContent: String?
                var keywords: String?

                if let argsJson = block.toolInputArgs,
                   let data = argsJson.data(using: .utf8),
                   let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if isWrite {
                        writtenContent = dict["content"] as? String
                    } else {
                        keywords = dict["keywords"] as? String
                    }
                }

                // Build a meaningful detail preview
                let detail: String
                if isWrite, let written = writtenContent {
                    // Show what was written
                    let firstLine = written.components(separatedBy: "\n").first(where: { !$0.isEmpty }) ?? ""
                    detail = String(firstLine.prefix(100))
                } else if !isWrite {
                    // Show keywords + result summary
                    let resultLines = block.content.components(separatedBy: "\n").filter { !$0.isEmpty }
                    if let kw = keywords, !kw.isEmpty {
                        let matchCount = resultLines.filter { $0.hasPrefix("---") || $0.hasPrefix("## ") }.count
                        detail = String(format: AppLocalized("Search: %@"), kw)
                            + (matchCount > 0
                                ? " (" + String(format: AppLocalized("%lld files"), Int64(matchCount)) + ")"
                                : "")
                    } else {
                        detail = String((resultLines.first ?? "").prefix(100))
                    }
                } else {
                    detail = String(block.content.prefix(100))
                }

                items.append(ToolMemoryItem(
                    title: summary,
                    detail: detail,
                    content: block.content,
                    isWrite: isWrite,
                    writtenContent: writtenContent,
                    keywords: keywords
                ))
            }
        }
        return items
    }
}

// MARK: - Content Detail

private struct MemoryContentView: View {
    let title: String
    let content: String
    let fileURL: URL?

    @State private var editedContent: String = ""
    @State private var isEditing = false
    @State private var saved = false

    var body: some View {
        Group {
            if isEditing {
                TextEditor(text: $editedContent)
                    .font(.system(.caption, design: .monospaced))
                    .padding(.horizontal, 8)
            } else {
                ScrollView {
                    Text(content)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .compatTextSelection(.enabled)
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .compatTopBarTrailing) {
                if fileURL != nil {
                    if isEditing {
                        Button(AppLocalized("Save")) {
                            save()
                        }
                    } else {
                        Button {
                            editedContent = content
                            isEditing = true
                        } label: {
                            Image(systemName: CompatSymbol.resolve("pencil"))
                        }
                    }
                }
            }
        }
        .overlay(Group {
            if saved {
                Text(AppLocalized("Saved"))
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .compatBackground(CompatMaterial.ultraThin, in: Capsule())
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }, alignment: .bottom)
    }

    private func save() {
        guard let url = fileURL else { return }
        do {
            try editedContent.write(to: url, atomically: true, encoding: .utf8)
            // SOUL.md needs the same side effects SoulStore.save() does:
            // refresh the in-memory metadata cache (so the chat header /
            // SystemPromptBuilder pick up the new identity) and mark it
            // dirty for iCloud sync. Without these, edits in this sheet
            // would land on disk but the running app + peer devices
            // would keep using the stale identity until next launch.
            if url.lastPathComponent == "SOUL.md" {
                SoulStore.refreshCache()
                Task { await ChatStore.shared.markDirty(recordType: "SoulV2", recordId: "soul") }
            }
            isEditing = false
            withAnimation { saved = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                withAnimation { saved = false }
            }
        } catch {
            // stay in editing mode on failure
        }
    }
}

// MARK: - Memory Write Detail (with revoke)

private struct MemoryWriteDetailView: View {
    let item: SessionMemoryView.ToolMemoryItem
    @Environment(\.presentationMode) private var presentationMode
    @State private var isEditing = false
    @State private var editedContent: String = ""
    @State private var showRevokeAlert = false
    @State private var revokeResult: String?
    @State private var showResultAlert = false
    @State private var saved = false

    var body: some View {
        Group {
            if isEditing {
                TextEditor(text: $editedContent)
                    .font(.system(.caption, design: .monospaced))
                    .padding(.horizontal, 8)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let written = item.writtenContent {
                            SectionHeader(title: AppLocalized("Written Content"))
                            Text(written)
                                .font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal)
                                .compatTextSelection(.enabled)
                        }

                        SectionHeader(title: AppLocalized("Tool Result"))
                        Text(item.content)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal)
                            .compatTextSelection(.enabled)
                    }
                    .padding(.vertical, 8)
                }
            }
        }
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .compatTopBarTrailing) {
                if isEditing {
                    Button(AppLocalized("Save")) { saveEdit() }
                } else {
                    if item.writtenContent != nil {
                        Button {
                            editedContent = item.writtenContent ?? ""
                            isEditing = true
                        } label: {
                            Image(systemName: CompatSymbol.resolve("pencil"))
                        }
                    }
                    Button {
                        showRevokeAlert = true
                    } label: {
                        Image(systemName: CompatSymbol.resolve("arrow.uturn.backward"))
                    }
                    .disabled(item.writtenContent == nil)
                }
            }
        }
        .overlay(Group {
            if saved {
                Text(AppLocalized("Saved"))
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .compatBackground(CompatMaterial.ultraThin, in: Capsule())
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }, alignment: .bottom)
        .compatAlert(AppLocalized("Revoke Memory"), isPresented: $showRevokeAlert,
            message: AppLocalized("Remove this memory entry from the daily log? This cannot be undone.")) {

            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {

            }
            CompatAlertAction(AppLocalized("Revoke"), role: .destructive) {
                revokeResult = revokeEntry()
                showResultAlert = true

            }
        }
        .compatAlert(revokeResult ?? "", isPresented: $showResultAlert) {

            CompatAlertAction(AppLocalized("OK")) {
                if revokeResult?.hasPrefix("Removed") == true {
                    presentationMode.wrappedValue.dismiss()
                }

            }
        }
    }

    private func saveEdit() {
        guard let written = item.writtenContent else { return }
        let result = replaceEntryInLog(oldContent: written, newContent: editedContent)
        if result != nil {
            isEditing = false
            withAnimation { saved = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                withAnimation { saved = false }
            }
        }
    }

    /// Find entry matching `oldContent` in daily logs and replace its body with `newContent`.
    /// Returns the filename on success, nil on failure.
    private func replaceEntryInLog(oldContent: String, newContent: String) -> String? {
        let fm = FileManager.default
        let memDir = AIChatViewModel.minisMemoryPersistentDir
        let dateFmt = DateFormatter()
        dateFmt.dateFormat = "yyyy-MM-dd"
        let candidates = [
            dateFmt.string(from: Date()),
            dateFmt.string(from: Date().addingTimeInterval(-86400))
        ]

        for dateStr in candidates {
            let fileURL = memDir.appendingPathComponent("\(dateStr).md")
            guard fm.fileExists(atPath: fileURL.path),
                  let fileContent = try? String(contentsOf: fileURL, encoding: .utf8) else {
                continue
            }

            let pattern = "<!-- \\d{4}-\\d{2}-\\d{2} \\d{2}:\\d{2}:\\d{2} -->\n"
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }

            let nsContent = fileContent as NSString
            let matches = regex.matches(in: fileContent, range: NSRange(location: 0, length: nsContent.length))

            for (i, match) in matches.enumerated() {
                let contentStart = match.range.location + match.range.length
                let entryEnd: Int
                if i + 1 < matches.count {
                    entryEnd = matches[i + 1].range.location
                } else {
                    entryEnd = nsContent.length
                }

                let bodyRange = NSRange(location: contentStart, length: entryEnd - contentStart)
                let body = nsContent.substring(with: bodyRange)
                let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
                let trimmedOld = oldContent.trimmingCharacters(in: .whitespacesAndNewlines)

                if trimmedBody == trimmedOld {
                    let replacement = newContent.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n"
                    let newFileContent = nsContent.replacingCharacters(in: bodyRange, with: replacement)
                    if let _ = try? newFileContent.write(to: fileURL, atomically: true, encoding: .utf8) {
                        return dateStr
                    }
                }
            }
        }
        return nil
    }

    /// [T-ios-memory-write-revoke] Delegates to the shared revoker, which the
    /// tool capsule's long-press menu uses too — the entry-deletion logic must
    /// not drift between the two entry points.
    private func revokeEntry() -> String {
        guard let written = item.writtenContent else {
            return AppLocalized("No written content to revoke.")
        }
        return MemoryWriteRevoker.revoke(writtenContent: written)
    }
}

// MARK: - Memory Get Detail

private struct MemoryGetDetailView: View {
    let item: SessionMemoryView.ToolMemoryItem

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let kw = item.keywords, !kw.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: CompatSymbol.resolve("magnifyingglass"))
                            .foregroundColor(.secondary)
                        Text(kw)
                            .font(.subheadline.bold())
                    }
                    .padding(.horizontal)
                    .padding(.top, 8)
                }

                Text(item.content)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .compatTextSelection(.enabled)
            }
            .padding(.bottom)
        }
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Section Header

private struct SectionHeader: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.caption.bold())
            .foregroundColor(.secondary)
            .textCase(.uppercase)
            .padding(.horizontal)
    }
}
