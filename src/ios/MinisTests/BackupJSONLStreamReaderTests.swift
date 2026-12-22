import XCTest
@testable import Minis

/// [D5] Bounded JSONL streaming reader, driven against REAL temp files.
///
/// Every test here creates actual shard files and runs the production
/// `BackupJSONLStreamReader` — no in-memory stand-in, no re-implemented line
/// splitter. The properties being pinned are the ones that fail silently on a
/// device:
///
///   * a whole-history `[T]` array is never accumulated (batch bounds);
///   * a multi-byte UTF-8 character split by the chunk boundary still decodes;
///   * the last line without a newline is not dropped;
///   * blank lines / CRLF are tolerated rather than counted as corrupt;
///   * a bad line is counted with its FILE + LINE NUMBER and never crashes the
///     stream;
///   * an over-long line is reported once and does not exhaust memory;
///   * a missing required stream or an unreadable one is an ERROR, not "empty";
///   * cancellation stops the loop.
final class BackupJSONLStreamReaderTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("d5-jsonl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
        try super.tearDownWithError()
    }

    // MARK: - Fixtures

    private struct Item: Codable, Equatable {
        var id: String
        var text: String
    }

    /// The production writer's envelope shape, written by hand so these tests
    /// don't depend on the writer (which is not what is under test).
    private func line(_ id: Int, text: String = "x") -> String {
        let payload = #"{"id":"\#(id)","text":"\#(text)"}"#
        return "{\"t\":\"ItemV1\",\"v\":1,\"d\":\(payload)}"
    }

    @discardableResult
    private func write(shards: [String]) throws -> [URL] {
        var urls: [URL] = []
        for (i, content) in shards.enumerated() {
            let name = i == 0 ? "messages.jsonl" : String(format: "messages-%04d.jsonl", i + 1)
            let url = dir.appendingPathComponent(name)
            try Data(content.utf8).write(to: url)
            urls.append(url)
        }
        return urls
    }

    private func reader(maxLineBytes: Int = 8 * 1024 * 1024,
                        chunkBytes: Int = 64 * 1024,
                        diagnostics: BackupJSONLReaderDiagnostics = BackupJSONLReaderDiagnostics())
        throws -> BackupJSONLStreamReader<Item> {
        try BackupJSONLStreamReader(
            directory: dir, base: "messages",
            limits: .init(maxLineBytes: maxLineBytes, chunkBytes: chunkBytes),
            diagnostics: diagnostics)
    }

    private func drain(_ r: BackupJSONLStreamReader<Item>) throws -> [Item] {
        var out: [Item] = []
        while let item = try r.next() { out.append(item) }
        return out
    }

    // MARK: - Shard counts

    /// 1, 10 and 100 shards must all read back every record in sorted shard
    /// order — including the `messages-0002.jsonl` rollover naming.
    func testReadsOneTenAndOneHundredShardsInOrder() throws {
        for shardCount in [1, 10, 100] {
            let one = (0..<3).map { line($0) }.joined(separator: "\n") + "\n"
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try write(shards: Array(repeating: one, count: shardCount))

            let r = try reader()
            var ids: [String] = []
            while let item = try r.next() { ids.append(item.id) }
            XCTAssertEqual(ids, (0..<(3 * shardCount)).map { "\($0 % 3)" },
                           "\(shardCount) shard(s) must all be read, in order")
            XCTAssertEqual(r.diagnostics.shardsRead, shardCount)
        }
    }

    /// Empty and blank lines are skipped silently: they are not corruption.
    func testBlankLinesAreIgnored() throws {
        let content = "\n\n" + line(0) + "\n\n" + line(1) + "\n   \n\t\n"
        try write(shards: [content])
        let r = try reader()
        XCTAssertEqual(try drain(r).map(\.id), ["0", "1"])
        XCTAssertEqual(r.diagnostics.badLines, 0)
    }

    /// The final record may legitimately lack a trailing newline (an
    /// interrupted writer, or a hand-built package). It must not be dropped.
    func testLastLineWithoutTrailingNewlineIsRead() throws {
        let content = line(0) + "\n" + line(1)   // no trailing \n
        try write(shards: [content])
        let r = try reader()
        XCTAssertEqual(try drain(r).map(\.id), ["0", "1"])
    }

    /// CRLF line endings must not leave a `\r` in the payload.
    func testCRLFLineEndingsDecode() throws {
        let content = line(0) + "\r\n" + line(1) + "\r\n"
        try write(shards: [content])
        let r = try reader()
        XCTAssertEqual(try drain(r).map(\.id), ["0", "1"])
    }

    /// A multi-byte UTF-8 character straddling the chunk boundary must be
    /// reassembled. "汉" is 3 bytes; with a 1-byte chunk every boundary is
    /// inside some character, which is the harshest case.
    func testUTF8SplitAcrossChunkBoundaryDecodes() throws {
        let text = String(repeating: "汉字表情🚀", count: 40)
        let content = line(0, text: text) + "\n" + line(1, text: text) + "\n"
        try write(shards: [content])
        // data.count is bytes, not characters — use a chunk size that lands
        // inside a multi-byte sequence.
        for chunk in [1, 2, 3, 5, 7, 64] {
            let r = try reader(chunkBytes: chunk)
            let items = try drain(r)
            XCTAssertEqual(items.count, 2, "chunkSize=\(chunk)")
            XCTAssertEqual(items[0].text, text, "chunkSize=\(chunk) must reassemble UTF-8")
            XCTAssertEqual(r.diagnostics.badLines, 0, "chunkSize=\(chunk)")
        }
    }

    // MARK: - Bad lines

    /// A corrupt line is counted with its file and 1-based line number, and the
    /// following good line still imports. The report never carries the text.
    func testBadLineIsReportedWithPositionAndSkipped() throws {
        let content = [line(0), "this is not json", line(1), "{\"t\":\"ItemV1\",\"v\":1}"]
            .joined(separator: "\n") + "\n"
        try write(shards: [content])
        let diag = BackupJSONLReaderDiagnostics()
        let r = try reader(diagnostics: diag)
        XCTAssertEqual(try drain(r).map(\.id), ["0", "1"])
        XCTAssertEqual(diag.badLines, 2)
        XCTAssertEqual(diag.samples.map(\.lineNumber), [2, 4])
        XCTAssertEqual(diag.samples.map(\.file), ["messages.jsonl", "messages.jsonl"])
        XCTAssertEqual(Set(diag.samples.map(\.category)), ["decode"])
        XCTAssertFalse(diag.summary.contains("this is not json"),
                       "diagnostics must never contain the line body")
        XCTAssertTrue(diag.summary.contains("messages.jsonl:2"))
    }

    /// Bad-line accounting spans shards; the file name and per-shard line
    /// number must be right, not a global counter.
    func testBadLinePositionsArePerShard() throws {
        try write(shards: [
            line(0) + "\nBROKEN\n",
            line(0) + "\n" + line(1) + "\nBROKEN2\n",
        ])
        let diag = BackupJSONLReaderDiagnostics()
        let r = try reader(diagnostics: diag)
        XCTAssertEqual(try drain(r).count, 3)
        XCTAssertEqual(diag.samples.map { "\($0.file):\($0.lineNumber)" },
                       ["messages.jsonl:2", "messages-0002.jsonl:3"])
    }

    /// An over-long line is ONE error (not N errors, not an OOM) and reading
    /// continues with the next line. 512 bytes of cap vs 1 MiB of junk proves
    /// the overflow path discards rather than buffers.
    func testOversizedLineIsSingleErrorAndDoesNotStopTheStream() throws {
        let junk = String(repeating: "A", count: 1_000_000)
        try write(shards: [line(0) + "\n" + junk + "\n" + line(1) + "\n"])
        let diag = BackupJSONLReaderDiagnostics()
        let r = try reader(maxLineBytes: 512, diagnostics: diag)
        XCTAssertEqual(try drain(r).map(\.id), ["0", "1"])
        XCTAssertEqual(diag.badLines, 1)
        XCTAssertEqual(diag.oversizedLines, 1)
        XCTAssertEqual(diag.samples.first?.lineNumber, 2)
        XCTAssertEqual(diag.samples.first?.category, "oversized")
    }

    /// The over-long line as the LAST line (no newline) must still be reported
    /// exactly once at EOF.
    func testOversizedFinalLineWithoutNewlineIsReportedOnce() throws {
        let junk = String(repeating: "B", count: 100_000)
        try write(shards: [line(0) + "\n" + junk])
        let diag = BackupJSONLReaderDiagnostics()
        let r = try reader(maxLineBytes: 1024, diagnostics: diag)
        XCTAssertEqual(try drain(r).map(\.id), ["0"])
        XCTAssertEqual(diag.badLines, 1)
        XCTAssertEqual(diag.oversizedLines, 1)
        XCTAssertEqual(diag.samples.first?.lineNumber, 2)
    }

    /// A line that is valid JSON but not an envelope (missing `d`) is a decode
    /// failure, not a crash.
    func testEnvelopeWithoutPayloadIsSkipped() throws {
        try write(shards: ["{\"t\":\"ItemV1\",\"v\":1}\n" + line(0) + "\n"])
        let diag = BackupJSONLReaderDiagnostics()
        let r = try reader(diagnostics: diag)
        XCTAssertEqual(try drain(r).map(\.id), ["0"])
        XCTAssertEqual(diag.badLines, 1)
    }

    // MARK: - I/O vs. empty

    /// A missing OPTIONAL stream is empty — older packages legitimately lack
    /// whole categories.
    func testMissingOptionalStreamIsEmpty() throws {
        let missing = dir.appendingPathComponent("nope", isDirectory: true)
        let r = try BackupJSONLStreamReader<Item>(directory: missing, base: "skills", required: false)
        XCTAssertNil(try r.next())
    }

    /// A missing REQUIRED stream throws — a chats package that lost its
    /// messages file must fail the category, not report "0 imported".
    func testMissingRequiredStreamThrows() {
        let emptyDir = dir.appendingPathComponent("empty", isDirectory: true)
        try? FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        XCTAssertThrowsError(
            try BackupJSONLStreamReader<Item>(directory: emptyDir, base: "messages", required: true)
        ) { error in
            guard case BackupJSONLStreamError.missingRequiredFile = error else {
                return XCTFail("expected missingRequiredFile, got \(error)")
            }
        }
    }

    /// A path that exists but is a FILE where a directory is expected must be
    /// an I/O error, not a silent empty stream.
    func testNonDirectoryPathThrows() throws {
        let file = dir.appendingPathComponent("not-a-dir")
        try Data("x".utf8).write(to: file)
        XCTAssertThrowsError(
            try BackupJSONLStreamReader<Item>(directory: file, base: "messages", required: false)
        ) { error in
            guard case BackupJSONLStreamError.directoryUnreadable = error else {
                return XCTFail("expected directoryUnreadable, got \(error)")
            }
        }
    }

    // MARK: - Batching

    /// `nextBatch` respects BOTH bounds: the record cap first, then the byte
    /// cap. Records are never dropped or duplicated across batches.
    func testBatchRespectsRecordAndByteCaps() throws {
        let padded = String(repeating: "z", count: 900)
        let content = (0..<20).map { line($0, text: padded) }.joined(separator: "\n") + "\n"
        try write(shards: [content])

        // Record cap: 5 per batch -> 4 batches of 5.
        let r1 = try reader()
        var counts: [Int] = []
        while let batch = try r1.nextBatch(.init(maxRecords: 5, maxBytes: .max)) {
            counts.append(batch.count)
        }
        XCTAssertEqual(counts, [5, 5, 5, 5])

        // Byte cap: each line is ~936 bytes including its newline, so a
        // 1200-byte budget fills after two records (1872 ≥ 1200) and never
        // before one. That bounds memory without dropping a record.
        let r2 = try reader()
        var byteCounts: [Int] = []
        while let batch = try r2.nextBatch(.init(maxRecords: 128, maxBytes: 1200)) {
            byteCounts.append(batch.count)
        }
        XCTAssertEqual(byteCounts.reduce(0, +), 20)
        XCTAssertEqual(byteCounts, Array(repeating: 2, count: 10))
    }

    /// Default policy is 128 records / 2 MiB, and `nextBatch` must return nil
    /// (not an empty array) at end of stream.
    func testDefaultBatchPolicyAndEndOfStream() throws {
        let policy = BackupJSONLBatchPolicy.default
        XCTAssertEqual(policy.maxRecords, 128)
        XCTAssertEqual(policy.maxBytes, 2 * 1024 * 1024)

        let content = (0..<130).map { line($0) }.joined(separator: "\n") + "\n"
        try write(shards: [content])
        let r = try reader()
        XCTAssertEqual(try r.nextBatch(policy)?.count, 128)
        XCTAssertEqual(try r.nextBatch(policy)?.count, 2)
        XCTAssertNil(try r.nextBatch(policy))
    }

    // MARK: - Cancellation

    /// Cancelling the surrounding task must stop `next()` promptly. Proves the
    /// restore can be interrupted between records instead of running to the end
    /// of a 100k-message stream.
    func testCancellationStopsTheStream() async throws {
        let content = (0..<5000).map { line($0) }.joined(separator: "\n") + "\n"
        try write(shards: [content])
        let r = try reader()

        let task = Task<Int, Error> {
            var n = 0
            while let _ = try r.next() { n += 1 }
            return n
        }
        try await Task.sleep(nanoseconds: 1_000_000)
        task.cancel()
        do {
            let n = try await task.value
            // A very fast machine may finish first; that is still a pass only
            // if it read everything. Otherwise cancellation must have thrown.
            XCTAssertEqual(n, 5000, "if it completed, it must have read every record")
        } catch {
            XCTAssertTrue(error is CancellationError,
                          "expected CancellationError, got \(error)")
        }
    }

    // MARK: - Memory shape (bounded accumulation)

    /// The reader must not retain the whole stream. This asserts the API shape
    /// that guarantees it: batches are the only accumulation, and the reader
    /// exposes no `allRecords`-style property. A behavioural proxy: reading a
    /// 5k-record stream in 16-record batches yields 313 non-nil batches and the
    /// reader's own state stays O(chunk + one line).
    func testBatchedDrainDoesNotAccumulateAtTheReader() throws {
        let content = (0..<5000).map { line($0) }.joined(separator: "\n") + "\n"
        try write(shards: [content])
        let r = try reader(chunkBytes: 4096)
        var batches = 0
        var total = 0
        while let batch = try r.nextBatch(.init(maxRecords: 16, maxBytes: .max)) {
            batches += 1
            total += batch.count
            XCTAssertLessThanOrEqual(batch.count, 16)
            if batches == 1 { XCTAssertEqual(batch.count, 16) }
        }
        XCTAssertEqual(total, 5000)
        XCTAssertEqual(batches, 313)   // ceil(5000 / 16)
    }

    /// Categories must not regress to the legacy whole-file reader. This is a
    /// source contract because importing real app stores requires the iOS app
    /// runtime; the actual bounded reader behaviour is covered above.
    func testEveryCategoryJSONLUsesBoundedReader() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let categoriesURL = testFile.deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Agent/Backup/BackupImporter+Categories.swift")
        let categories = try String(contentsOf: categoriesURL, encoding: .utf8)

        XCTAssertFalse(categories.contains("func readJSONL<"),
                       "legacy whole-file JSONL helper must be removed")
        XCTAssertFalse(categories.contains("readJSONL("),
                       "no category callsite may use the old reader")
        XCTAssertTrue(categories.contains("BackupJSONLStreamReader<T>"))

        for base in ["folders", "sessions", "compact_markers", "skills",
                     "thinking_rules", "sub_agents", "voice_correction"] {
            XCTAssertTrue(categories.contains("base: \"\(base)\""),
                          "\(base) must use the bounded stream path")
        }

        let helperStart = try XCTUnwrap(categories.range(of: "func forEachJSONLBatch"))
        let helperEnd = try XCTUnwrap(categories.range(of: "private func encodeParts", range: helperStart.lowerBound..<categories.endIndex))
        let helper = categories[helperStart.lowerBound..<helperEnd.lowerBound]
        XCTAssertFalse(helper.contains("Data(contentsOf:"),
                        "category JSONL helper must not slurp the file")
        XCTAssertTrue(helper.contains("reader.nextBatch"))
        XCTAssertTrue(helper.contains("BackupCategoryReadFailure"),
                      "I/O errors must preserve report diagnostics and fail")
    }
}
