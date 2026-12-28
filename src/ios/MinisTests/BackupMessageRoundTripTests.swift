import XCTest
import SQLite3
@testable import Minis

/// [D4] Backup round-trip fidelity, driven by a REAL SQLite ChatStore and the
/// real `BackupMessageRecord` DTO.
///
/// The reported failure this pins: `ChatStore+Messages.swift` never selected
/// `messages.updated_at`, so the exporter could only write `createdAt`; the
/// importer then used `createdAt` as its LWW key. A T2 edit made inside the
/// same second as T1's creation was therefore invisible to a restore — the
/// local T2 row looked "not newer" than the T1 package and was silently kept
/// instead of being replaced by the backup the user asked for.
///
/// Fixtures (naming follows the work item):
///   T1 — original message, created and last modified at second S.
///   T2 — the SAME message id, edited within second S (`updated_at` bumped a
///        few hundred microseconds), new body.
///   T3 — a second edit, later, so a T3-local database must win over a T1
///        package.
/// Each test also checks the device-local columns: `error_info` must survive a
/// restore untouched, and `reasoning_echo` must be preserved when the package
/// has nothing valid to say.
@MainActor
final class BackupMessageRoundTripTests: XCTestCase {

    private var root: URL!
    private var store: ChatStore!
    private let sid = "11111111-1111-4111-8111-111111111111"
    private let mid = "22222222-2222-4222-8222-222222222222"

    /// A fixed second, so `createdAt` and every edit round to the same second.
    private let baseSecond: TimeInterval = 1_790_000_000

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("d4-roundtrip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = ChatStore(baseURL: root.appendingPathComponent("MinisChat", isDirectory: true))
    }

    override func tearDown() async throws {
        store = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private func createSession() async {
        _ = await store.restoreSession(
            ChatSession(id: sid, title: "D4", category: nil, modelId: "m",
                        createdAt: Date(timeIntervalSince1970: baseSecond),
                        updatedAt: Date(timeIntervalSince1970: baseSecond)),
            memoryEnabled: true, modelBinding: nil)
    }

    private func parts(_ text: String) -> [ContentPart] { [.text(text)] }

    /// Insert T1 directly, then optionally bump `updated_at` by `deltaMicros`
    /// to model an edit. `appendMessages` writes `updated_at = created_at`, so
    /// the bump is what a real `updateMessageParts` does afterwards.
    private func seedT1(text: String, deltaMicros: Int64 = 0,
                        usage: StoredTokenUsage? = nil,
                        reasoning: String? = nil,
                        echo: String? = nil,
                        interruptCount: Int = 0) async throws {
        // The restore write refuses an orphan message; every fixture that seeds
        // through this helper needs its fixed-id parent session first. Calling
        // this again for an existing session is an LWW no-op.
        await createSession()
        let created = Date(timeIntervalSince1970: baseSecond)
        let encoder = JSONEncoder()
        let partsJSON = String(data: try encoder.encode(parts(text)), encoding: .utf8)!
        let usageJSON = usage.flatMap { try? encoder.encode($0) }
            .flatMap { String(data: $0, encoding: .utf8) }
        let outcome = try await store.restoreMessageFromBackup(
            id: mid, sessionId: sid, role: "assistant",
            partsJson: partsJSON, createdAt: created,
            tokenUsageJson: usageJSON, sortOrder: 0,
            reasoningContent: reasoning, streamInterruptCount: interruptCount,
            updatedAt: created.addingTimeInterval(Double(deltaMicros) / 1_000_000),
            modelId: "gpt-5.6-sol", modelDisplayName: "GPT 5.6 Sol",
            providerType: "openAI", providerInstanceId: "inst-1",
            reasoningEchoJSON: echo)
        expectInserted(outcome)
    }

    /// Simulate a later in-place edit exactly as `updateMessageParts` does:
    /// new `parts_json` + a chosen `updated_at`, leaving device-local columns
    /// alone.
    private func editBody(_ text: String, at date: Date) async throws {
        let encoder = JSONEncoder()
        let partsJSON = String(data: try encoder.encode(parts(text)), encoding: .utf8)!
        let ok = await store.rewritePartsForTesting(messageId: mid,
                                                   partsJSON: partsJSON,
                                                   updatedAt: date)
        XCTAssertTrue(ok)
    }

    private func currentRow() async -> ChatStore.MessageRowState? {
        await store.messageRowState(id: mid)
    }

    private func decodedBody(_ row: ChatStore.MessageRowState) -> String {
        guard let data = row.partsJSON.data(using: .utf8),
              let parts = try? JSONDecoder().decode([ContentPart].self, from: data),
              case .text(let s)? = parts.first else { return "" }
        return s
    }

    private func expectInserted(_ outcome: ChatStore.RestoreOutcome,
                                file: StaticString = #filePath, line: UInt = #line) {
        guard case .inserted = outcome else {
            return XCTFail("expected .inserted, got \(outcome)", file: file, line: line)
        }
    }

    private func expectUpdated(_ outcome: ChatStore.RestoreOutcome,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard case .updated = outcome else {
            return XCTFail("expected .updated, got \(outcome)", file: file, line: line)
        }
    }

    private func expectSkippedLocalNewer(_ outcome: ChatStore.RestoreOutcome,
                                         file: StaticString = #filePath, line: UInt = #line) {
        guard case .skippedLocalNewer = outcome else {
            return XCTFail("expected .skippedLocalNewer, got \(outcome)", file: file, line: line)
        }
    }

    // MARK: - The core property: an edit inside the same second survives

    /// T1 created at second S, T2 edited 300 µs later — the case the old
    /// whole-second comparison could not see. Exporting here must carry a
    /// modification time strictly after `createdAt` and land it on restore.
    func testSameSecondEditProducesDistinctUpdatedAtMicros() async throws {
        try await seedT1(text: "v1")
        // 300 microseconds later: same Date second, different micros.
        let edit = Date(timeIntervalSince1970: baseSecond + 0.000_300)
        try await editBody("v2", at: edit)

        let rows = await store.loadMessagesForBackup(sessionId: sid)
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        // Precondition: the DB really holds a sub-second modification time.
        XCTAssertEqual(try XCTUnwrap(row.updatedAt).timeIntervalSince1970,
                       baseSecond + 0.000_300, accuracy: 0.000_001)

        let record = BackupMessageRecord(message: row.message,
                                         updatedAt: row.updatedAt ?? row.message.createdAt)
        let micros = try XCTUnwrap(record.updatedAtMicros)
        XCTAssertEqual(micros, Int64((baseSecond + 0.000_300) * 1_000_000))
        XCTAssertGreaterThan(micros, BackupMessageRecord.micros(from: row.message.createdAt),
                             "a same-second edit must sort after creation")
        // And it round-trips through the DTO exactly.
        XCTAssertEqual(BackupMessageRecord.date(fromMicros: micros).timeIntervalSince1970,
                       baseSecond + 0.000_300, accuracy: 0.000_001)
    }

    /// The restore LWW decision must use the microsecond field, not createdAt.
    /// A row restored from a package with a later micros value must replace the
    /// local row; the same package at createdAt resolution would have been
    /// judged "not newer" and skipped.
    func testRestoreAcceptsNewerMicrosEvenInSameSecond() async throws {
        try await seedT1(text: "local-v2")
        try await editBody("local-v2", at: Date(timeIntervalSince1970: baseSecond + 0.000_500))

        // A package row that is one microsecond NEWER than the local row.
        let created = Date(timeIntervalSince1970: baseSecond)
        let incoming = Date(timeIntervalSince1970: baseSecond + 0.000_501)
        let encoder = JSONEncoder()
        let partsJSON = String(data: try encoder.encode(parts("from-package")), encoding: .utf8)!
        let record = BackupMessageRecord(
            id: mid, sessionId: sid, role: .assistant, parts: parts("from-package"),
            createdAt: created, updatedAtMicros: BackupMessageRecord.micros(from: incoming),
            tokenUsage: nil, reasoningContent: nil, streamInterruptCount: 0, sortOrder: 0,
            modelId: nil, modelDisplayName: nil, providerType: nil,
            providerInstanceId: nil, reasoningEchoJSON: nil)

        let outcome = try await store.restoreMessageFromBackup(
            id: record.id, sessionId: record.sessionId, role: record.role.rawValue,
            partsJson: partsJSON, createdAt: record.createdAt,
            tokenUsageJson: nil, sortOrder: record.sortOrder,
            reasoningContent: nil, streamInterruptCount: 0,
            updatedAt: record.resolvedUpdatedAt,
            modelId: nil, modelDisplayName: nil, providerType: nil,
            providerInstanceId: nil, reasoningEchoJSON: nil)
        expectUpdated(outcome)
        let fetchedRow = await currentRow()
        let row = try XCTUnwrap(fetchedRow)
        XCTAssertEqual(decodedBody(row), "from-package")
        XCTAssertEqual(try XCTUnwrap(row.updatedAt).timeIntervalSince1970,
                       baseSecond + 0.000_501, accuracy: 0.000_001)
    }

    /// Old package: no `updatedAtMicros` key at all. `resolvedUpdatedAt` must
    /// fall back to `createdAt` — never to restore-time "now", which would
    /// overwrite a newer local edit.
    func testLegacyPackageWithoutUpdatedAtFallsBackToCreatedAt() throws {
        let json = """
        {"t":"MessageV2","v":1,"d":{
          "id":"m1","sessionId":"s1","role":"assistant",
          "parts":[{"type":"text","value":"old"}],
          "createdAt":"2026-01-02T03:04:05Z",
          "streamInterruptCount":0,"sortOrder":7}}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let envelope = try decoder.decode(BackupRecordEnvelope<BackupMessageRecord>.self,
                                          from: Data(json.utf8))
        let record = envelope.d
        XCTAssertNil(record.updatedAtMicros)
        XCTAssertEqual(record.resolvedUpdatedAt, record.createdAt)
        XCTAssertLessThan(record.resolvedUpdatedAt.timeIntervalSinceNow, 0,
                          "a legacy package must not resolve to restore-time now")
        XCTAssertEqual(record.sortOrder, 7)
    }

    /// A legacy package restored onto a local row edited later must NOT win.
    func testLegacyPackageDoesNotOverwriteNewerLocalEdit() async throws {
        try await seedT1(text: "v1")
        try await editBody("edited-later", at: Date(timeIntervalSince1970: baseSecond + 60))

        let legacyCreated = Date(timeIntervalSince1970: baseSecond)
        let record = BackupMessageRecord(
            id: mid, sessionId: sid, role: .assistant, parts: parts("stale"),
            createdAt: legacyCreated, updatedAtMicros: nil,
            tokenUsage: nil, reasoningContent: nil, streamInterruptCount: 0, sortOrder: 0,
            modelId: nil, modelDisplayName: nil, providerType: nil,
            providerInstanceId: nil, reasoningEchoJSON: nil)
        let encoder = JSONEncoder()
        let partsJSON = String(data: try encoder.encode(record.parts), encoding: .utf8)!
        let outcome = try await store.restoreMessageFromBackup(
            id: record.id, sessionId: sid, role: "assistant",
            partsJson: partsJSON, createdAt: record.createdAt,
            tokenUsageJson: nil, sortOrder: 0, reasoningContent: nil,
            streamInterruptCount: 0, updatedAt: record.resolvedUpdatedAt,
            modelId: nil, modelDisplayName: nil, providerType: nil,
            providerInstanceId: nil, reasoningEchoJSON: nil)
        expectSkippedLocalNewer(outcome)
        let fetchedRow = await currentRow()
        let row = try XCTUnwrap(fetchedRow)
        XCTAssertEqual(decodedBody(row), "edited-later")
    }

    // MARK: - errorInfo / reasoningEcho local-value protection

    /// `error_info` never travels. A restore that updates the body must leave
    /// the local error string exactly as it was — the old `INSERT OR REPLACE`
    /// would have re-created the row without that column.
    func testRestoreUpdatePreservesLocalErrorInfo() async throws {
        try await seedT1(text: "v1")
        let ok = await store.setErrorInfoForTesting(messageId: mid, text: "quota exceeded")
        XCTAssertTrue(ok)

        let encoder = JSONEncoder()
        let partsJSON = String(data: try encoder.encode(parts("v2-from-backup")), encoding: .utf8)!
        _ = try await store.restoreMessageFromBackup(
            id: mid, sessionId: sid, role: "assistant", partsJson: partsJSON,
            createdAt: Date(timeIntervalSince1970: baseSecond),
            tokenUsageJson: nil, sortOrder: 0, reasoningContent: nil,
            streamInterruptCount: 0,
            updatedAt: Date(timeIntervalSince1970: baseSecond + 5),
            modelId: nil, modelDisplayName: nil, providerType: nil,
            providerInstanceId: nil, reasoningEchoJSON: nil)

        let fetchedRow = await currentRow()
        let row = try XCTUnwrap(fetchedRow)
        XCTAssertEqual(decodedBody(row), "v2-from-backup")
        XCTAssertEqual(row.errorInfo, "quota exceeded",
                       "error_info is device-local and must survive a restore")
    }

    /// A local `reasoning_echo` must survive when the package has none (old
    /// package). This is exactly the column `INSERT OR REPLACE` would blank.
    func testRestoreUpdatePreservesLocalReasoningEchoWhenPackageHasNone() async throws {
        let echo = makeEchoJSON(providerKind: "openai-responses", modelId: "gpt-5.6-sol",
                                upstream: "openai-official", id: "rs_123")
        try await seedT1(text: "v1", echo: echo)

        let encoder = JSONEncoder()
        let partsJSON = String(data: try encoder.encode(parts("v2")), encoding: .utf8)!
        _ = try await store.restoreMessageFromBackup(
            id: mid, sessionId: sid, role: "assistant", partsJson: partsJSON,
            createdAt: Date(timeIntervalSince1970: baseSecond),
            tokenUsageJson: nil, sortOrder: 0, reasoningContent: nil,
            streamInterruptCount: 0,
            updatedAt: Date(timeIntervalSince1970: baseSecond + 5),
            modelId: nil, modelDisplayName: nil, providerType: nil,
            providerInstanceId: nil, reasoningEchoJSON: nil)

        let fetchedRow = await currentRow()
        let row = try XCTUnwrap(fetchedRow)
        XCTAssertEqual(row.reasoningEchoJSON, echo,
                       "an old package must not NULL a locally valid reasoning_echo")
    }

    /// A freshly inserted row from a package that carries no echo must have
    /// NULL, not a fabricated value.
    func testRestoreInsertWithoutEchoLeavesReasoningEchoNull() async throws {
        await createSession()
        try await seedT1(text: "fresh")
        let fetchedRow = await currentRow()
        let row = try XCTUnwrap(fetchedRow)
        XCTAssertNil(row.reasoningEchoJSON)
        XCTAssertNil(row.errorInfo)
    }

    // MARK: - reasoningEcho gate

    func testLocalResponsesEchoSurvivesSQLiteCopyAndCompactedTailButNotExport() async throws {
        await createSession()
        let echo = ReasoningEcho(providerKind: "openai-responses", modelId: "model-a",
                                 upstreamIdentity: "relay-a", mintingInstanceId: "account-a",
                                 items: [.openaiReasoning(id: "rs_1", encryptedContent: "opaque+/=", summary: ["s"]),
                                         .openaiReasoning(id: "rs_2", encryptedContent: nil, summary: [])])
        let wire = try XCTUnwrap(echo.persistableJSON)
        var row = RawMessage(id: mid, sessionId: sid, role: .assistant, parts: parts("answer"), createdAt: Date())
        row.reasoningEchoJSON = wire
        row.providerInstanceId = "account-a"
        let written = await store.appendMessage(row)
        XCTAssertTrue(written)
        let reopened = ChatStore(baseURL: root.appendingPathComponent("MinisChat", isDirectory: true))
        let rows = await reopened.loadMessages(sessionId: sid)
        let stored = try XCTUnwrap(rows.first)
        let copied = SessionForkManager.localCopy(of: stored, id: "new-id", sessionId: "new-sid")
        XCTAssertEqual(copied.reasoningEchoJSON, wire)
        XCTAssertEqual(copied.providerInstanceId, "account-a")
        var assistant = copied.toAgentMessage { _ in URL(fileURLWithPath: "/unused") }
        assistant.dbMessageId = copied.id
        var marker = CompactMarker(id: "mk", sessionId: copied.sessionId, summary: "summary",
                                   firstKeptSortOrder: 0, compactedCount: 1, createdAt: Date(),
                                   uiBoundarySortOrder: nil, boundaryMessageId: "before",
                                   firstKeptMessageId: nil, lastCompactedMessageId: "before")
        marker.version = 2
        var before = AgentMessage(role: .user, parts: [.text("pre")])
        before.dbMessageId = "before"
        let helpers = AIChatViewModel.EffectiveHistoryHelpers(
            walkBack: { i, _, _ in .init(priorIdx: 0, userTextTurnsFound: 1, messageCount: i + 1, stopReason: "reachedStart") },
            nthFromLastUserText: { _ in nil }, trimWarmUp: { warm, _, _ in (warm, true) })
        var drop: [String: Int] = [:]
        let compacted = AIChatViewModel.effectiveHistory([before, AgentMessage(role: .user, parts: [.text("q")]), assistant],
                                                        marker: marker, warmUpDrop: &drop, helpers: helpers)
        let restored = try XCTUnwrap(compacted.last?.reasoningEcho)
        XCTAssertEqual(restored.items.count, 2)
        guard case .openaiReasoning(let id, let blob, let summary)? = restored.items.first else {
            return XCTFail("missing item")
        }
        XCTAssertEqual(id, "rs_1")
        XCTAssertEqual(blob, "opaque+/=")
        XCTAssertEqual(summary, ["s"])
        XCTAssertTrue(restored.permitsEncryptedReplay(upstream: "relay-a", instance: "account-a"))
        XCTAssertFalse(restored.permitsEncryptedReplay(upstream: "relay-b", instance: "account-a"))
        XCTAssertFalse(restored.permitsEncryptedReplay(upstream: "relay-a", instance: "account-b"))
        XCTAssertFalse(restored.permitsEncryptedReplay(upstream: "relay-a", instance: nil))
        let exported = try XCTUnwrap(BackupMessageRecord(message: stored, updatedAt: Date()).reasoningEchoJSON)
        XCTAssertFalse(exported.contains("opaque"))
        XCTAssertTrue(exported.contains("rs_1"))
        XCTAssertNil(BackupMessageRecord.validatedReasoningEchoForRestore(wire))
        XCTAssertEqual(BackupMessageRecord.validatedReasoningEchoForRestore(exported), exported)
        let head = try XCTUnwrap(ReasoningEcho(persistedJSON: exported))
        XCTAssertFalse(head.permitsEncryptedReplay(upstream: "relay-a", instance: "account-a"))
    }

    func testReasoningEchoGateAcceptsPersistableHead() {
        let echo = makeEchoJSON(providerKind: "openai-responses", modelId: "gpt-5.6-sol",
                                upstream: "relay-a", id: "rs_1")
        XCTAssertEqual(BackupMessageRecord.validatedReasoningEchoForRestore(echo), echo)
    }

    func testReasoningEchoGateRejectsEncryptedPayload() {
        // An untrusted package must never introduce a local opaque payload.
        let withEncrypted = """
        {"providerKind":"openai-responses","modelId":"gpt-5.6-sol",
         "upstreamIdentity":"relay-a",
         "items":[{"id":"rs_1","summary":["s"],"encrypted_content":"Zm9v"}]}
        """
        XCTAssertNil(BackupMessageRecord.validatedReasoningEchoForRestore(withEncrypted))
        let camel = """
        {"providerKind":"openai-responses","modelId":"m","items":[
          {"id":"rs_1","summary":[],"encryptedContent":"Zm9v"}]}
        """
        XCTAssertNil(BackupMessageRecord.validatedReasoningEchoForRestore(camel))
    }

    func testReasoningEchoGateRejectsUnknownProtocol() {
        XCTAssertNil(BackupMessageRecord.validatedReasoningEchoForRestore(
            #"{"providerKind":"future-provider","items":"not-an-array"}"#))
        XCTAssertNil(BackupMessageRecord.validatedReasoningEchoForRestore(#"{"unrelated":true}"#))
        XCTAssertNil(BackupMessageRecord.validatedReasoningEchoForRestore(nil))
        XCTAssertNil(BackupMessageRecord.validatedReasoningEchoForRestore(""))
    }

    // MARK: - Per-field fidelity

    /// One message carrying every portable field: parts (text + tool use +
    /// tool result + media ref), tokenUsage (incl. estimator fields),
    /// attribution, reasoningContent, streamInterruptCount, sortOrder and a
    /// valid reasoningEcho. Export → DTO JSON → decode → restore into an empty
    /// database must reproduce all of them.
    func testFullFieldFidelityAcrossExportAndRestore() async throws {
        let usage = StoredTokenUsage(
            inputTokens: 1234, outputTokens: 567, cacheCreationTokens: 89,
            cacheReadTokens: 42, latestContextTokens: 999,
            estimatedRequestTokens: 4000, estimatedFixedTokens: 150,
            calibrationModelId: "gpt-5.6-sol", estimatorVersion: 3)
        let echo = makeEchoJSON(providerKind: "openai-responses", modelId: "gpt-5.6-sol",
                                upstream: "relay-a", id: "rs_full")
        let richParts: [ContentPart] = [
            .text("hello"),
            .toolUse(ToolUse(toolUseId: "tu1", name: "shell_execute",
                             input: #"{"command":"ls"}"#, description: "list",
                             thoughtSignature: "sig-abc")),
            .toolResult(ToolResult(toolUseId: "tu1", output: "a.txt", success: true,
                                   mediaRef: nil, snapshot: nil, pageURL: nil,
                                   status: "success")),
            .mediaRef(MediaRef(id: "m1", relativePath: "chats/x/a.png",
                               mimeType: "image/png", originalFileName: "a.png",
                               linuxPath: "/var/minis/a.png")),
        ]
        let created = Date(timeIntervalSince1970: baseSecond)
        let updated = Date(timeIntervalSince1970: baseSecond + 2.000_004)
        let encoder = JSONEncoder()
        let partsJSON = String(data: try encoder.encode(richParts), encoding: .utf8)!
        let usageJSON = String(data: try encoder.encode(usage), encoding: .utf8)!

        await createSession()
        let inserted = try await store.restoreMessageFromBackup(
            id: mid, sessionId: sid, role: "assistant", partsJson: partsJSON,
            createdAt: created, tokenUsageJson: usageJSON, sortOrder: 12,
            reasoningContent: "step by step", streamInterruptCount: 2,
            updatedAt: updated, modelId: "gpt-5.6-sol",
            modelDisplayName: "GPT 5.6 Sol", providerType: "openAI",
            providerInstanceId: "inst-1", reasoningEchoJSON: echo)
        expectInserted(inserted)

        // Export query -> DTO -> wire bytes -> decode (what a re-import sees).
        let rows = await store.loadMessagesForBackup(sessionId: sid)
        let row = try XCTUnwrap(rows.first)
        let record = BackupMessageRecord(message: row.message,
                                        updatedAt: row.updatedAt ?? row.message.createdAt)
        let wire = try JSONEncoder.iso8601Encoder.encode(BackupRecordEnvelope(t: "MessageV2", d: record))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(BackupRecordEnvelope<BackupMessageRecord>.self, from: wire).d

        XCTAssertEqual(decoded.parts, richParts)
        XCTAssertEqual(decoded.tokenUsage, usage)
        XCTAssertEqual(decoded.modelId, "gpt-5.6-sol")
        XCTAssertEqual(decoded.modelDisplayName, "GPT 5.6 Sol")
        XCTAssertEqual(decoded.providerType, "openAI")
        XCTAssertEqual(decoded.providerInstanceId, "inst-1")
        XCTAssertEqual(decoded.reasoningContent, "step by step")
        XCTAssertEqual(decoded.streamInterruptCount, 2)
        XCTAssertEqual(decoded.sortOrder, 12)
        XCTAssertEqual(decoded.reasoningEchoJSON, echo)
        // error_info is not a field of the DTO at all: encoding the record must
        // not emit an `errorInfo` key.
        let wireText = String(data: wire, encoding: .utf8) ?? ""
        XCTAssertFalse(wireText.contains("errorInfo"))
        XCTAssertFalse(wireText.contains("error_info"))

        // Fresh database: everything must come back byte-for-byte.
        let otherRoot = root.appendingPathComponent("RestoreTarget", isDirectory: true)
        let other = ChatStore(baseURL: otherRoot)
        _ = await other.restoreSession(
            ChatSession(id: sid, title: "target", category: nil, modelId: "m",
                        createdAt: created, updatedAt: updated),
            memoryEnabled: true, modelBinding: nil)
        let restoreOutcome = try await other.restoreMessageFromBackup(
            id: decoded.id, sessionId: decoded.sessionId, role: decoded.role.rawValue,
            partsJson: String(data: try encoder.encode(decoded.parts), encoding: .utf8)!,
            createdAt: decoded.createdAt,
            tokenUsageJson: String(data: try encoder.encode(try XCTUnwrap(decoded.tokenUsage)),
                                   encoding: .utf8),
            sortOrder: decoded.sortOrder, reasoningContent: decoded.reasoningContent,
            streamInterruptCount: decoded.streamInterruptCount,
            updatedAt: decoded.resolvedUpdatedAt,
            modelId: decoded.modelId, modelDisplayName: decoded.modelDisplayName,
            providerType: decoded.providerType, providerInstanceId: decoded.providerInstanceId,
            reasoningEchoJSON: BackupMessageRecord.validatedReasoningEchoForRestore(
                decoded.reasoningEchoJSON))
        expectInserted(restoreOutcome)

        let back = await other.loadMessagesForBackup(sessionId: sid)
        let backRow = try XCTUnwrap(back.first)
        XCTAssertEqual(backRow.message.parts, richParts)
        XCTAssertEqual(backRow.message.tokenUsage, usage)
        XCTAssertEqual(backRow.message.modelId, "gpt-5.6-sol")
        XCTAssertEqual(backRow.message.modelDisplayName, "GPT 5.6 Sol")
        XCTAssertEqual(backRow.message.providerType, "openAI")
        XCTAssertEqual(backRow.message.providerInstanceId, "inst-1")
        XCTAssertEqual(backRow.message.reasoningContent, "step by step")
        XCTAssertEqual(backRow.message.streamInterruptCount, 2)
        XCTAssertEqual(backRow.message.sortOrder, 12)
        XCTAssertEqual(backRow.message.reasoningEchoJSON, echo)
    }

    /// Ordering: restoring a package restores the package's `sort_order`, and
    /// `loadMessages` keeps the documented `(sort_order, created_at, id)` order.
    func testOrderingAndSortOrderSurviveRestore() async throws {
        await createSession()
        let encoder = JSONEncoder()
        // Insert in a deliberately scrambled order; sort_order is authoritative.
        for (i, text) in ["third", "first", "second"].enumerated() {
            let order = [2, 0, 1][i]
            let partsJSON = String(data: try encoder.encode(parts(text)), encoding: .utf8)!
            _ = try await store.restoreMessageFromBackup(
                id: "msg-\(order)", sessionId: sid, role: "assistant",
                partsJson: partsJSON, createdAt: Date(timeIntervalSince1970: baseSecond),
                tokenUsageJson: nil, sortOrder: order, reasoningContent: nil,
                streamInterruptCount: 0, updatedAt: Date(timeIntervalSince1970: baseSecond),
                modelId: nil, modelDisplayName: nil, providerType: nil,
                providerInstanceId: nil, reasoningEchoJSON: nil)
        }
        let loaded = await store.loadMessages(sessionId: sid)
        XCTAssertEqual(loaded.map(\.id), ["msg-0", "msg-1", "msg-2"])
        XCTAssertEqual(loaded.map(\.sortOrder), [0, 1, 2])
    }

    /// Re-importing the same package is a no-op: no duplicate row, no error.
    func testRepeatedImportIsIdempotent() async throws {
        try await seedT1(text: "v1")
        let rows = await store.loadMessagesForBackup(sessionId: sid)
        let row = try XCTUnwrap(rows.first)
        let record = BackupMessageRecord(message: row.message,
                                        updatedAt: row.updatedAt ?? row.message.createdAt)
        let encoder = JSONEncoder()
        let partsJSON = String(data: try encoder.encode(record.parts), encoding: .utf8)!
        for _ in 0..<3 {
            let outcome = try await store.restoreMessageFromBackup(
                id: record.id, sessionId: record.sessionId, role: record.role.rawValue,
                partsJson: partsJSON, createdAt: record.createdAt,
                tokenUsageJson: nil, sortOrder: record.sortOrder,
                reasoningContent: nil, streamInterruptCount: 0,
                updatedAt: record.resolvedUpdatedAt,
                modelId: nil, modelDisplayName: nil, providerType: nil,
                providerInstanceId: nil, reasoningEchoJSON: nil)
            expectSkippedLocalNewer(outcome)
        }
        let all = await store.loadMessagesForBackup(sessionId: sid)
        XCTAssertEqual(all.count, 1, "repeat imports must not duplicate rows")
    }

    // MARK: - Helpers

    private func makeEchoJSON(providerKind: String, modelId: String,
                              upstream: String, id: String) -> String {
        """
        {"providerKind":"\(providerKind)","modelId":"\(modelId)",
         "upstreamIdentity":"\(upstream)",
         "items":[{"id":"\(id)","summary":["thought"]}]}
        """
    }
}

// MARK: - Small test-only conveniences

extension JSONEncoder {
    /// The encoder configuration the backup writer uses, so tests exercise the
    /// same wire bytes rather than an ad-hoc encoding.
    static var iso8601Encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }
}
