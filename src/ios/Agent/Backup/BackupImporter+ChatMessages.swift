import Foundation

// MARK: - D5 · Streaming chat-message restore
//
// The messages stream is the only one large enough to matter: a 100k-message
// account used to be read as one `Data`, split into `[Substring]`, decoded into
// a full `[RawMessage]`, and only then written — three whole-history copies
// resident at once, right before a restore that already copies session
// directories.
//
// This file replaces that loop with `BackupJSONLStreamReader`:
//
//   * shards are read in sorted order, line by line, in 64 KiB chunks;
//   * lines are decoded one at a time and written one at a time;
//   * records are handed to the store in bounded batches
//     (`BackupJSONLBatchPolicy.default` = 128 records or 2 MiB, whichever
//     comes first), and each batch is released before the next is requested;
//   * a bad line contributes a content-free diagnostic (file + line number +
//     category) instead of a silent `try?` skip;
//   * an I/O failure on the messages stream FAILS the chats category, so a
//     restore can no longer report "0 imported" as success when the file
//     could not be read at all.
//
// INTEGRATION (D2/D3): the caller passes `allowedSessionIds`. That set is D2's
// permission decision and this function must keep honoring it — a message
// whose session is not in the set is counted as skipped and never written.
// Passing `nil` means "no permission filter" (this branch's behaviour before
// D2 merges).

extension BackupImporter {

    /// Counters returned to `importChats`. A value type rather than `inout` so
    /// nothing is held across the `await` on `ChatStore`.
    struct ChatMessagesImportResult {
        var imported = 0
        var updated = 0
        var skipped = 0
        var permissionSkipped = 0
        var unreadable = 0
        var failed: String?
        var linesScanned = 0
        var shardsRead = 0
        var badLines = 0
        var warnings: [String] = []

        /// Fold into the category report, keeping any counters the caller
        /// already accumulated (folder/session rows).
        mutating func merge(into report: inout CategoryReport) {
            report.imported += imported
            report.updated += updated
            report.skipped += skipped
            report.filesSkippedByPermission += permissionSkipped
            report.unreadable += unreadable
            report.linesScanned += linesScanned
            report.shardsRead += shardsRead
            report.badLines += badLines
            report.warnings.append(contentsOf: warnings)
            if let failed { report.failed = failed }
        }
    }

    /// Streaming replacement for the small-category `readJSONL` helper.
    ///
    /// Same tolerance contract (one bad line never kills the file) but built on
    /// `BackupJSONLStreamReader`, so it no longer slurps a whole shard with
    /// `try? Data(contentsOf:)`. `required == false` keeps an absent stream as
    /// an empty result — correct for categories older packages simply do not
    /// contain — while an UNREADABLE directory or shard still throws.
    func readJSONLStreaming<T: Codable>(_ dir: URL,
                                        base: String,
                                        as type: T.Type,
                                        required: Bool = false,
                                        result: inout ChatMessagesImportResult) throws -> [T] {
        let diagnostics = BackupJSONLReaderDiagnostics()
        let reader: BackupJSONLStreamReader<T> = try BackupJSONLStreamReader(
            directory: dir, base: base, required: required, diagnostics: diagnostics)
        defer { reader.close() }
        var out: [T] = []
        while let record = try reader.next() { out.append(record) }
        result.linesScanned += diagnostics.linesRead
        result.shardsRead += diagnostics.shardsRead
        result.badLines += diagnostics.badLines
        if diagnostics.hasProblems {
            result.warnings.append("\(base): \(diagnostics.summary)")
        }
        return out
    }

    /// Restore every `data/messages*.jsonl` record, in order, in bounded
    /// batches. Throws on I/O and cancellation; per-line decode failures are
    /// counted and reported, never thrown.
    ///
    /// - Parameter allowedSessionIds: D2's restore-permission set. `nil` = the
    ///   pre-D2 behaviour (no filter).
    func importChatMessagesStreaming(dataDir: URL,
                                     store: ChatStore,
                                     allowedSessionIds: Set<String>?) async throws
        -> ChatMessagesImportResult {
        var result = ChatMessagesImportResult()
        let diagnostics = BackupJSONLReaderDiagnostics()
        // An absent messages stream is valid: BackupJSONLWriter only creates a
        // shard on its first write, so a backup of empty chats has no file.
        // Directory/permission/read failures still throw; they are never
        // mistaken for an empty stream.
        let reader: BackupJSONLStreamReader<BackupMessageRecord> = try BackupJSONLStreamReader(
            directory: dataDir, base: "messages", required: false, diagnostics: diagnostics)
        defer { reader.close() }

        let policy = BackupJSONLBatchPolicy.default
        while true {
            guard let batch = try reader.nextBatch(policy), !batch.isEmpty else { break }
            for msg in batch {
                if let allowed = allowedSessionIds, !allowed.contains(msg.sessionId) {
                    result.skipped += 1
                    result.permissionSkipped += 1
                    continue
                }
                await restoreOneMessage(msg, store: store, result: &result)
            }
            // No reference to `batch` survives the loop body: the next
            // `nextBatch` call is made with the previous array already out of
            // scope, so a 100k-message history is never resident at once.
        }

        result.linesScanned += diagnostics.linesRead
        result.shardsRead += diagnostics.shardsRead
        result.badLines += diagnostics.badLines
        if diagnostics.hasProblems {
            result.warnings.append("messages: \(diagnostics.summary)")
        }
        return result
    }

    /// Decode → validate → write one record. Never throws for a single row:
    /// a row-level failure is counted so the rest of the history still lands.
    private func restoreOneMessage(_ msg: BackupMessageRecord,
                                   store: ChatStore,
                                   result: inout ChatMessagesImportResult) async {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let partsJSON: String
        do {
            let data = try encoder.encode(msg.parts)
            partsJSON = String(data: data, encoding: .utf8) ?? "[]"
        } catch {
            result.unreadable += 1
            result.warnings.append("messages: unencodable parts for \(msg.id.prefix(8))")
            return
        }
        let usageJSON: String?
        if let usage = msg.tokenUsage {
            usageJSON = (try? encoder.encode(usage))
                .flatMap { String(data: $0, encoding: .utf8) }
        } else {
            usageJSON = nil
        }

        // [D4] `updatedAt` comes from the package's microsecond field and only
        // falls back to `createdAt` when the field is absent (old package).
        // Never `Date()` — restore time is not a modification time.
        let resolvedUpdatedAt = msg.resolvedUpdatedAt
        // [D4] Never resurrect an encrypted payload; an absent/invalid echo
        // leaves a local value untouched (the store's COALESCE does that).
        let echo = BackupMessageRecord.validatedReasoningEchoForRestore(msg.reasoningEchoJSON)

        do {
            let outcome = try await store.restoreMessageFromBackup(
                id: msg.id, sessionId: msg.sessionId, role: msg.role.rawValue,
                partsJson: partsJSON, createdAt: msg.createdAt,
                tokenUsageJson: usageJSON, sortOrder: msg.sortOrder,
                reasoningContent: msg.reasoningContent,
                streamInterruptCount: msg.streamInterruptCount,
                updatedAt: resolvedUpdatedAt,
                modelId: msg.modelId, modelDisplayName: msg.modelDisplayName,
                providerType: msg.providerType,
                providerInstanceId: msg.providerInstanceId,
                reasoningEchoJSON: echo)
            switch outcome {
            case .inserted: result.imported += 1
            case .updated: result.updated += 1
            case .skippedLocalNewer, .skippedNoParent: result.skipped += 1
            // The wrapper translates these into throws for the streaming
            // caller; keep the switch exhaustive if that policy changes.
            case .skippedRunning:
                result.skipped += 1
                result.permissionSkipped += 1
            case .failed(let reason):
                result.unreadable += 1
                if result.failed == nil { result.failed = reason }
            }
        } catch BackupRestoreWriteError.sessionRunning {
            result.skipped += 1
            result.permissionSkipped += 1
        } catch {
            result.unreadable += 1
            // First failure wins so the category surfaces a stable reason even
            // if many rows fail.
            if result.failed == nil {
                result.failed = (error as NSError).localizedDescription
            }
        }
    }
}
