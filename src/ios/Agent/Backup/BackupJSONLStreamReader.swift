import Foundation

// MARK: - D5 · Bounded, line-incremental JSONL stream reader
//
// The backup importer used to read every shard with `Data(contentsOf:)` and
// accumulate every decoded record into `[T]` before touching the store — three
// copies of a large chat history (file bytes, decoded envelope, decoded record)
// live at once, and `try?` around the read/decode turned an I/O failure into an
// empty category reported as success.
//
// This reader keeps the same §2.2 rule-3 tolerance ("one bad line never kills
// the file") while making the memory profile flat:
//
//   * Shards are listed once, sorted, and read in order.
//   * File bytes are consumed in fixed-size chunks (`chunkBytes`) with a small
//     carry buffer. Lines are split on `0x0A` at the BYTE level, so a UTF-8
//     sequence that straddles a chunk boundary is reassembled before decoding.
//   * A single line is capped at `maxLineBytes`. An over-cap line is reported
//     once and discarded without buffering the rest — one pathological line
//     cannot exhaust memory.
//   * `nextBatch` hands records back in bounded batches (128 records or 2 MiB,
//     whichever comes first), so the caller never holds the whole stream.
//   * I/O failures throw. A missing stream is only "empty" when the caller says
//     it is optional; a required stream throws `missingRequiredFile`.
//   * `next()` calls `Task.checkCancellation()` before every line, so an
//     expensive restore can be stopped between records.
//
// Nothing here knows about chat models: it is a pure Foundation reader so the
// tests can drive it with real temp files without a database.

/// I/O-level failures. A decode failure is NOT one of these — it is counted in
/// `BackupJSONLReaderDiagnostics` and the line is skipped, preserving the
/// format's per-line tolerance.
enum BackupJSONLStreamError: LocalizedError, Equatable {
    /// The directory holding the stream could not be listed, or the entry is
    /// not usable. `path` is a last path component, never file content.
    case directoryUnreadable(path: String, reason: String)
    /// `required == true` but no shard `base*.jsonl` exists.
    case missingRequiredFile(name: String)
    /// A shard existed but could not be opened for reading.
    case openFailed(file: String, reason: String)
    /// A shard opened but a read failed partway through.
    case readFailed(file: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .directoryUnreadable(let path, let reason):
            return "Backup data folder could not be read (\(path)): \(reason)"
        case .missingRequiredFile(let name):
            return "Backup is missing required data file \(name)"
        case .openFailed(let file, let reason):
            return "Backup data file \(file) could not be opened: \(reason)"
        case .readFailed(let file, let reason):
            return "Backup data file \(file) could not be read: \(reason)"
        }
    }
}

/// Per-stream counters. Deliberately carries position + category only — never
/// the line body, which may contain private chat text.
final class BackupJSONLReaderDiagnostics {
    struct BadLine: Equatable {
        /// Shard file name, e.g. `messages-0002.jsonl`.
        let file: String
        /// 1-based line number WITHIN that shard (blank lines count too).
        let lineNumber: Int
        /// `"decode"` (not a valid envelope), `"oversized"` (exceeded
        /// `maxLineBytes`), or `"io"` for a shard that could not be read.
        let category: String
    }

    private(set) var shardsRead = 0
    private(set) var linesRead = 0
    private(set) var recordsDecoded = 0
    private(set) var badLines = 0
    private(set) var oversizedLines = 0
    private(set) var samples: [BadLine] = []

    /// Bounded so a systematically corrupt package cannot balloon the report.
    let sampleCap: Int

    init(sampleCap: Int = 20) {
        self.sampleCap = max(1, sampleCap)
    }

    func noteShardOpened() { shardsRead += 1 }
    func noteLine() { linesRead += 1 }
    func noteRecordDecoded() { recordsDecoded += 1 }

    func noteBadLine(file: String, lineNumber: Int, category: String) {
        badLines += 1
        if category == "oversized" { oversizedLines += 1 }
        guard samples.count < sampleCap else { return }
        samples.append(BadLine(file: file, lineNumber: lineNumber, category: category))
    }

    var hasProblems: Bool { badLines > 0 }

    /// Human-readable, content-free summary for `CategoryReport.warnings`.
    var summary: String {
        var parts: [String] = []
        if badLines > 0 { parts.append("\(badLines) unreadable line(s)") }
        if oversizedLines > 0 { parts.append("\(oversizedLines) over-long line(s)") }
        let head = parts.isEmpty ? "no issues" : parts.joined(separator: ", ")
        let positions = samples.map { "\($0.file):\($0.lineNumber)[\($0.category)]" }
            .joined(separator: ", ")
        return positions.isEmpty ? head : "\(head) — \(positions)"
    }
}

/// Batch policy: commit when either bound is reached, whichever comes first.
struct BackupJSONLBatchPolicy: Equatable {
    var maxRecords: Int
    var maxBytes: Int

    static let `default` = BackupJSONLBatchPolicy(
        maxRecords: 128,
        maxBytes: 2 * 1024 * 1024)

    init(maxRecords: Int = 128, maxBytes: Int = 2 * 1024 * 1024) {
        self.maxRecords = max(1, maxRecords)
        self.maxBytes = max(1, maxBytes)
    }
}

/// Synchronous, single-threaded line reader. Create one per (directory, base)
/// stream, call `next()` / `nextBatch()` until nil, then `close()`.
final class BackupJSONLStreamReader<T: Codable> {
    struct Limits: Equatable {
        /// Hard cap for one logical line, excluding the newline. 8 MiB is far
        /// above the largest legitimate message (parts + reasoning + a base64
        /// tool snapshot) while still bounding a corrupt package.
        var maxLineBytes: Int = 8 * 1024 * 1024
        /// Bytes pulled from the file per `read`. 64 KiB keeps the carry
        /// buffer small and the syscall count sane.
        var chunkBytes: Int = 64 * 1024

        // Computed, not stored: Swift does not allow static stored properties
        // on a type nested inside a generic type.
        static var `default`: Limits { Limits() }
    }

    /// Envelope header + payload. `t` is the writer's record type
    /// (`MessageV2`, `SessionV2`, …) and `v` its per-record version, so a
    /// caller can apply an explicit unknown-type policy instead of silently
    /// accepting anything that decodes.
    struct DecodedRecord {
        let type: String
        let version: Int
        let payload: T
    }

    let diagnostics: BackupJSONLReaderDiagnostics
    private let shardURLs: [URL]
    private let limits: Limits
    private let decoder: JSONDecoder

    private var shardIndex = 0
    private var handle: FileHandle?
    private var currentFileName = ""
    private var lineNumber = 0
    private var carry = Data()
    private var overflowMode = false
    private var lineQueue: [RawLine] = []
    private var queueCursor = 0

    /// Byte length (including the newline) of the most recent record returned
    /// by `next()`. Used by `nextBatch()` for the 2 MiB gate.
    private(set) var lastRecordBytes = 0

    private struct RawLine {
        let data: Data
        let oversized: Bool
    }

    /// Local envelope decoder, tolerant of a missing `t`/`v` exactly as
    /// `BackupRecordEnvelope` is on the write side.
    private struct Envelope: Decodable {
        let t: String
        let v: Int
        let d: T

        enum CodingKeys: String, CodingKey { case t, v, d }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            t = try c.decodeIfPresent(String.self, forKey: .t) ?? ""
            v = try c.decodeIfPresent(Int.self, forKey: .v) ?? 1
            d = try c.decode(T.self, forKey: .d)
        }
    }

    init(directory: URL,
         base: String,
         required: Bool = false,
         limits: Limits = .default,
         diagnostics: BackupJSONLReaderDiagnostics = BackupJSONLReaderDiagnostics()) throws {
        self.limits = limits
        self.diagnostics = diagnostics

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder

        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            let ns = error as NSError
            let missing = ns.domain == NSCocoaErrorDomain
                && (ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError)
            if missing {
                if required {
                    throw BackupJSONLStreamError.missingRequiredFile(name: "\(base).jsonl")
                }
                names = []
            } else {
                throw BackupJSONLStreamError.directoryUnreadable(
                    path: directory.lastPathComponent,
                    reason: ns.localizedDescription)
            }
        }

        let matching = names.filter { name in
            name == "\(base).jsonl"
                || (name.hasPrefix("\(base)-") && name.hasSuffix(".jsonl"))
        }.sorted { lhs, rhs in
            // Plain string sort is WRONG here: "-" (0x2D) sorts before "."
            // (0x2E), so `messages-0002.jsonl` would come before the first
            // shard `messages.jsonl`. Order by the numeric suffix, with the
            // unsuffixed first shard at 1.
            Self.shardOrdinal(lhs, base: base) < Self.shardOrdinal(rhs, base: base)
        }

        if matching.isEmpty && required {
            throw BackupJSONLStreamError.missingRequiredFile(name: "\(base).jsonl")
        }
        self.shardURLs = matching.map { directory.appendingPathComponent($0) }
    }

    /// The exporter's file index is a single, unwrapped JSONL file, not a
    /// `t/v/d` stream. Do not discover neighboring shards or apply envelope
    /// defaults (in particular the date strategy) to its records.
    private init(indexFile: URL, chunkBytes: Int) {
        shardURLs = [indexFile]
        limits = Limits(maxLineBytes: Int.max, chunkBytes: max(1, chunkBytes))
        diagnostics = BackupJSONLReaderDiagnostics()
        decoder = JSONDecoder()
    }

    static func forEachIndexRecord(at url: URL, chunkBytes: Int = 64 * 1024,
                                   _ visit: (T) -> Void) throws {
        let reader = BackupJSONLStreamReader<T>(indexFile: url, chunkBytes: chunkBytes)
        defer { reader.close() }
        while let line = try reader.nextRawLine() {
            guard !line.data.isEmpty,
                  let entry = try? reader.decoder.decode(T.self, from: line.data) else { continue }
            visit(entry)
        }
    }

    deinit {
        try? handle?.close()
    }

    /// `messages.jsonl` → 1, `messages-0007.jsonl` → 7. Anything unparseable
    /// sorts last so a foreign name can never jump ahead of shard 1.
    private static func shardOrdinal(_ name: String, base: String) -> Int {
        if name == "\(base).jsonl" { return 1 }
        let stem = name.hasSuffix(".jsonl") ? String(name.dropLast(6)) : name
        let prefix = "\(base)-"
        guard stem.hasPrefix(prefix) else { return Int.max }
        return Int(stem.dropFirst(prefix.count)) ?? Int.max
    }

    func close() {
        try? handle?.close()
        handle = nil
    }

    /// Next decoded record with its envelope header, or nil at end of stream.
    ///
    /// Throws only for I/O (`BackupJSONLStreamError`) or cancellation
    /// (`CancellationError`). A line that fails to decode or is over the size
    /// cap is reported in `diagnostics` and skipped.
    func nextRecord() throws -> DecodedRecord? {
        while true {
            try Task.checkCancellation()
            guard let raw = try nextRawLine() else { return nil }
            diagnostics.noteLine()
            if raw.oversized {
                diagnostics.noteBadLine(file: currentFileName,
                                        lineNumber: lineNumber,
                                        category: "oversized")
                continue
            }
            var bytes = raw.data
            if bytes.last == 0x0D { bytes.removeLast() }   // CRLF tolerance
            if bytes.isEmpty { continue }
            if bytes.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) { continue }
            do {
                let envelope = try decoder.decode(Envelope.self, from: bytes)
                diagnostics.noteRecordDecoded()
                lastRecordBytes = bytes.count + 1
                return DecodedRecord(type: envelope.t, version: envelope.v,
                                     payload: envelope.d)
            } catch {
                diagnostics.noteBadLine(file: currentFileName,
                                        lineNumber: lineNumber,
                                        category: "decode")
                continue
            }
        }
    }

    /// Convenience for streams that only care about the payload.
    func next() throws -> T? {
        try nextRecord()?.payload
    }

    /// Up to `policy.maxRecords` records / `policy.maxBytes` bytes, whichever
    /// comes first. Returns nil at end of stream. The returned array is the
    /// only accumulated state, and the caller is expected to release it before
    /// asking for the next batch.
    func nextBatch(_ policy: BackupJSONLBatchPolicy = .default) throws -> [T]? {
        var batch: [T] = []
        batch.reserveCapacity(min(policy.maxRecords, 32))
        var bytes = 0
        while batch.count < policy.maxRecords && bytes < policy.maxBytes {
            guard let record = try next() else { break }
            batch.append(record)
            bytes += lastRecordBytes
        }
        return batch.isEmpty ? nil : batch
    }

    // MARK: - Line assembly

    private func nextRawLine() throws -> RawLine? {
        while true {
            if queueCursor < lineQueue.count {
                let line = lineQueue[queueCursor]
                queueCursor += 1
                lineNumber += 1
                return line
            }
            lineQueue.removeAll(keepingCapacity: true)
            queueCursor = 0

            // An oversized line can span the rest of a shard. Cancellation
            // must still work while discarding it, before the next newline.
            try Task.checkCancellation()
            let chunk = try readChunk()
            if chunk.isEmpty {
                // End of the current shard: flush an unterminated last line.
                if overflowMode {
                    overflowMode = false
                    carry.removeAll(keepingCapacity: false)
                    lineNumber += 1
                    return RawLine(data: Data(), oversized: true)
                }
                if !carry.isEmpty {
                    let line = carry
                    carry.removeAll(keepingCapacity: false)
                    lineNumber += 1
                    return RawLine(data: line, oversized: false)
                }
                guard try advanceShard() else { return nil }
                continue
            }
            split(chunk)
        }
    }

    /// Split one chunk into complete lines, preserving a trailing partial line
    /// in `carry`. Byte-level, so multi-byte UTF-8 sequences split across
    /// chunks are reassembled intact.
    private func split(_ chunk: Data) {
        var cursor = chunk.startIndex
        while cursor < chunk.endIndex {
            guard let newline = chunk[cursor...].firstIndex(of: 0x0A) else {
                let tail = chunk[cursor...]
                if overflowMode {
                    // Still discarding; nothing to keep.
                } else if carry.count + tail.count > limits.maxLineBytes {
                    overflowMode = true
                    carry.removeAll(keepingCapacity: false)
                } else {
                    carry.append(contentsOf: tail)
                }
                return
            }

            let piece = chunk[cursor..<newline]
            if overflowMode {
                lineQueue.append(RawLine(data: Data(), oversized: true))
                overflowMode = false
                carry.removeAll(keepingCapacity: false)
            } else if carry.isEmpty {
                if piece.count > limits.maxLineBytes {
                    lineQueue.append(RawLine(data: Data(), oversized: true))
                } else {
                    lineQueue.append(RawLine(data: Data(piece), oversized: false))
                }
            } else {
                if carry.count + piece.count > limits.maxLineBytes {
                    lineQueue.append(RawLine(data: Data(), oversized: true))
                } else {
                    carry.append(contentsOf: piece)
                    lineQueue.append(RawLine(data: carry, oversized: false))
                }
                carry.removeAll(keepingCapacity: false)
            }
            cursor = chunk.index(after: newline)
        }
    }

    private func readChunk() throws -> Data {
        guard let handle else { return Data() }
        do {
            #if canImport(ObjectiveC)
            return try autoreleasepool { try handle.read(upToCount: limits.chunkBytes) ?? Data() }
            #else
            return try handle.read(upToCount: limits.chunkBytes) ?? Data()
            #endif
        } catch {
            throw BackupJSONLStreamError.readFailed(
                file: currentFileName,
                reason: (error as NSError).localizedDescription)
        }
    }

    private func advanceShard() throws -> Bool {
        try? handle?.close()
        handle = nil
        carry.removeAll(keepingCapacity: false)
        overflowMode = false
        lineQueue.removeAll(keepingCapacity: true)
        queueCursor = 0

        guard shardIndex < shardURLs.count else { return false }
        let url = shardURLs[shardIndex]
        shardIndex += 1
        currentFileName = url.lastPathComponent
        lineNumber = 0
        do {
            handle = try FileHandle(forReadingFrom: url)
            diagnostics.noteShardOpened()
            return true
        } catch {
            // An unopenable shard is an I/O failure, not an empty stream: the
            // caller must be able to tell "no messages" from "could not read
            // the messages".
            handle = nil
            throw BackupJSONLStreamError.openFailed(
                file: currentFileName,
                reason: (error as NSError).localizedDescription)
        }
    }
}
