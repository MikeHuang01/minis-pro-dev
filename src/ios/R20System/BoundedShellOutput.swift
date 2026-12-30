import Foundation

// R20 system runtime core (Foundation-only, no UIKit / libish / ObjC).
//
// 1) Agent shell pipe output is bounded at the point bytes enter the reader:
//    the first 64 KiB of each job are kept as head; the newest 192 KiB are kept
//    in a segmented tail ring. Both stdout and stderr share the same job budget.
//    Once full, bytes are still counted and consumed, so the guest pipe never
//    stalls. Truncation is always explicit in the result; a bounded per-job
//    file stream can be supplied when the caller needs a complete export.
// 2) Each byte is decoded incrementally as UTF-8 (split multibyte characters
//    are retained across reads), CR/LF state is carried across chunks, and no
//    unbounded "unfinished line" string is ever accumulated. Long lines are
//    streamed in fixed segments instead of rescanning/deleting a huge string.
// 3) A small main-queue coalescer schedules at most one pending UI batch; the
//    caller supplies the identity-checked commit closure and the final flush.

struct R20ShellOutputBudget: Equatable, Sendable {
    let headBytes: Int
    let tailBytes: Int
    let maxDisplaySegmentBytes: Int
    let artifactBytes: Int

    static let standard = R20ShellOutputBudget(
        headBytes: 64 * 1024,
        tailBytes: 192 * 1024,
        maxDisplaySegmentBytes: 16 * 1024,
        artifactBytes: 4 * 1024 * 1024
    )

    init(headBytes: Int, tailBytes: Int, maxDisplaySegmentBytes: Int, artifactBytes: Int) {
        self.headBytes = max(0, headBytes)
        self.tailBytes = max(0, tailBytes)
        self.maxDisplaySegmentBytes = max(1, maxDisplaySegmentBytes)
        self.artifactBytes = max(0, artifactBytes)
    }
}

struct R20ShellOutputCounters: Equatable, Sendable {
    var bytesTotal: Int64 = 0
    var bytesRetained: Int64 = 0
    var omittedHead: Int64 = 0
    var omittedTail: Int64 = 0
    var bytesDroppedAfterFull: Int64 = 0
    var displaySegments: Int64 = 0
    var artifactBytesWritten: Int64 = 0
    var artifactTruncated: Bool = false
}

/// Segmented head/tail ring. No `Data.removeFirst` on a growing buffer: each
/// segment is at most `segmentSize`, so appending beyond the tail budget drops
/// whole old segments and only trims one boundary segment.
final class R20BoundedOutputRing {
    private let budget: R20ShellOutputBudget
    private var headSegments: [Data] = []
    private var headCount = 0
    private var tailSegments: [Data] = []
    private var tailCount = 0
    private var total = 0
    private(set) var counters = R20ShellOutputCounters()
    private(set) var isTruncated = false

    init(budget: R20ShellOutputBudget = .standard) {
        self.budget = budget
    }

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        let segmentSize = max(1, min(budget.maxDisplaySegmentBytes, 16 * 1024))
        var offset = 0
        while offset < data.count {
            let end = min(offset + segmentSize, data.count)
            appendSegment(data[offset..<end])
            offset = end
        }
    }

    private func appendSegment(_ slice: Data.SubSequence) {
        let segment = Data(slice)
        guard !segment.isEmpty else { return }
        let n = segment.count
        total += n
        counters.bytesTotal += Int64(n)
        if headCount < budget.headBytes {
            let room = budget.headBytes - headCount
            let take = min(room, n)
            let head = Data(segment.prefix(take))
            headSegments.append(head)
            headCount += head.count
            if take < n {
                appendTail(Data(segment.dropFirst(take)))
            }
            return
        }
        appendTail(segment)
    }

    private func appendTail(_ segment: Data) {
        guard !segment.isEmpty else { return }
        if budget.tailBytes == 0 {
            counters.bytesDroppedAfterFull += Int64(segment.count)
            isTruncated = true
            return
        }
        tailSegments.append(segment)
        tailCount += segment.count
        if tailCount > budget.tailBytes {
            var overflow = tailCount - budget.tailBytes
            isTruncated = true
            while overflow > 0, let first = tailSegments.first {
                if first.count <= overflow {
                    tailSegments.removeFirst()
                    tailCount -= first.count
                    overflow -= first.count
                } else {
                    tailSegments[0] = Data(first.dropFirst(overflow))
                    tailCount -= overflow
                    overflow = 0
                }
            }
        }
    }

    /// Bytes that must be skipped before the kept tail begins. Counts are
    /// derived from the actual retained segments and always equal bytesTotal.
    var omittedBytes: Int64 {
        let retained = Int64(headCount + tailCount)
        return max(0, Int64(total) - retained)
    }

    func makeResult(truncatedReason: String? = nil) -> R20BoundedShellOutput {
        counters.bytesRetained = Int64(headCount + tailCount)
        counters.omittedHead = 0
        counters.omittedTail = omittedBytes
        let truncated = isTruncated || truncatedReason != nil
        return R20BoundedShellOutput(head: Data(headSegments.flatMap { $0 }),
                                     tail: Data(tailSegments.flatMap { $0 }),
                                     counters: counters, isTruncated: truncated,
                                     truncatedReason: truncatedReason)
    }

    var retainedByteCount: Int { headCount + tailCount }
}

struct R20BoundedShellOutput: Equatable, Sendable {
    let head: Data
    let tail: Data
    let counters: R20ShellOutputCounters
    let isTruncated: Bool
    let truncatedReason: String?

    var bytesTotal: Int64 { counters.bytesTotal }
    var bytesOmitted: Int64 { counters.omittedTail + counters.omittedHead }

    /// Human-readable lossless-for-retained-bytes view. The omission marker is
    /// always present when truncated, so callers cannot mistake a clipped result
    /// for a complete one. Decoding is permissive here; the streaming reader
    /// has already handled split UTF-8 across chunks.
    func text() -> String {
        let headText = String(decoding: head, as: UTF8.self)
        let tailText = String(decoding: tail, as: UTF8.self)
        guard isTruncated else { return headText + tailText }
        let omitted = bytesOmitted
        let reason = truncatedReason.map { " (\($0))" } ?? ""
        let marker = "\n…[output truncated: \(omitted) bytes omitted\(reason); total \(bytesTotal) bytes]…\n"
        if head.isEmpty { return marker + tailText }
        if tail.isEmpty { return headText + marker }
        return headText + marker + tailText
    }
}

/// Incremental UTF-8 decoder + CR/LF carry. Bytes are fed as they arrive; a
/// split 2/3/4-byte character is held in a tiny fixed buffer until completed.
/// Invalid bytes become U+FFFD, and line boundaries are reported as segments
/// capped at `maxSegmentBytes` so one huge unterminated line never allocates
/// an unbounded String.
final class R20IncrementalOutputDecoder {
    private var utf8Pending: [UInt8] = []
    private var pendingCR = false
    private var line = Data()
    private var pendingLead: [UInt8] = []
    private let maxSegmentBytes: Int

    init(maxSegmentBytes: Int = 16 * 1024) {
        self.maxSegmentBytes = max(1, maxSegmentBytes)
    }

    struct Decoded: Equatable {
        var text: String
        var isPartialCR: Bool
    }

    /// Feeds a raw chunk. Returns display text for all complete lines/partial
    /// CR segments and any unterminated-line fragments emitted because they
    /// reached the segment cap. `isFinal` flushes incomplete UTF-8 and the
    /// pending CR/line at EOF.
    func feed(_ bytes: Data, isFinal: Bool = false) -> [Decoded] {
        var output: [Decoded] = []
        let input = [UInt8](bytes)
        var index = 0
        while index < input.count {
            let byte = input[index]
            var need = 0
            if byte < 0x80 { need = 1 }
            else if (0xC2...0xDF).contains(byte) { need = 2 }
            else if (0xE0...0xEF).contains(byte) { need = 3 }
            else if (0xF0...0xF4).contains(byte) { need = 4 }

            // An invalid leading/continuation byte cannot start a valid scalar.
            if need == 0 {
                if !pendingLead.isEmpty {
                    emitReplacement(&output)
                    pendingLead.removeAll(keepingCapacity: true)
                }
                emitReplacement(&output)
                index += 1
                continue
            }
            if !pendingLead.isEmpty {
                // A new lead byte means the previous partial sequence was
                // truncated before it completed. Preserve its lead bytes as a
                // replacement scalar and reconsider this byte on its own.
                emitReplacement(&output)
                pendingLead.removeAll(keepingCapacity: true)
            }
            if need == 1 {
                emitByte(byte, to: &output)
                index += 1
                continue
            }
            // Need a multibyte scalar. If not enough bytes remain and this is
            // not EOF, retain the lead bytes (at most 3) across chunks.
            if index + need > input.count && !isFinal {
                pendingLead = Array(input[index...])
                break
            }
            let available = min(need, input.count - index)
            let candidate = Array(input[index..<(index + available)])
            if candidate.count == need, let scalar = String(bytes: candidate, encoding: .utf8),
               let only = scalar.unicodeScalars.first, scalar.unicodeScalars.count == 1 {
                emitScalar(only, to: &output)
                index += need
            } else {
                // Malformed or EOF-truncated sequence: one replacement, then
                // advance one byte so valid bytes after a bad lead are kept.
                emitReplacement(&output)
                index += 1
            }
        }
        if isFinal {
            if !pendingLead.isEmpty {
                emitReplacement(&output)
                pendingLead.removeAll(keepingCapacity: true)
            }
            if pendingCR { pendingCR = false }
            flushLine(&output)
        }
        return output
    }

    private func emitScalar(_ scalar: Unicode.Scalar, to output: inout [Decoded]) {
        if scalar == "\r" {
            if pendingCR { flushLine(&output) }
            pendingCR = true
            flushLine(&output, partialCR: true)
        } else if scalar == "\n" {
            if pendingCR { pendingCR = false } // CRLF consumed as one terminator
            else { flushLine(&output) }
        } else {
            if pendingCR { pendingCR = false }
            emitByte(Array(String(scalar).utf8), to: &output)
        }
    }

    private func emitReplacement(_ output: inout [Decoded]) {
        emitByte([0xEF, 0xBF, 0xBD], to: &output)
    }

    private func emitByte(_ byte: UInt8, to output: inout [Decoded]) {
        emitByte([byte], to: &output)
    }

    private func emitByte(_ bytes: [UInt8], to output: inout [Decoded]) {
        line.append(contentsOf: bytes)
        if line.count >= maxSegmentBytes {
            let text = String(decoding: line, as: UTF8.self)
            output.append(Decoded(text: text, isPartialCR: false))
            line.removeAll(keepingCapacity: true)
        }
    }

    private func flushLine(_ output: inout [Decoded], partialCR: Bool = false) {
        guard !line.isEmpty else { return }
        output.append(Decoded(text: String(decoding: line, as: UTF8.self), isPartialCR: partialCR))
        line.removeAll(keepingCapacity: true)
    }
}

/// Optional bounded export for callers that must preserve complete output.
/// Writes are capped per job and become explicit truncation at the cap; it is
/// never silently treated as a complete artifact. The sink is provided by the
/// caller so privacy-domain partitioning stays with the job/session owner.
final class R20BoundedArtifactWriter {
    private let limit: Int
    private var handle: FileHandle?
    private(set) var bytesWritten = 0
    private(set) var truncated = false

    init(limit: Int) {
        self.limit = max(0, limit)
    }

    @discardableResult
    func open(at url: URL, createDirectory: Bool = false) throws -> Bool {
        if createDirectory {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        }
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
        return handle != nil
    }

    func write(_ data: Data) {
        guard let handle, !data.isEmpty else { return }
        let room = limit - bytesWritten
        guard room > 0 else { truncated = true; return }
        let part = Data(data.prefix(room))
        do {
            try handle.write(contentsOf: part)
            bytesWritten += part.count
            if part.count < data.count { truncated = true }
        } catch {
            truncated = true
        }
    }

    func close() {
        try? handle?.close()
        handle = nil
    }

    deinit { close() }
}

/// Single-flight main-queue UI publication. The caller commits by identity;
/// this object only guarantees at most one queued flush and coalesces pending
/// updates into that one batch. Final flush is marked so terminal state cannot
/// be dropped behind a stale scheduled callback.
final class R20MainQueueCoalescer {
    private let interval: TimeInterval
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var scheduled = false
    private var dirty = false
    private var terminal = false
    private var closed = false

    init(interval: TimeInterval = 0.1, queue: DispatchQueue = .main) {
        self.interval = max(0.016, interval)
        self.queue = queue
    }

    func markDirty() {
        lock.lock()
        if closed || terminal { lock.unlock(); return }
        dirty = true
        if scheduled { lock.unlock(); return }
        scheduled = true
        lock.unlock()
        queue.asyncAfter(deadline: .now() + interval) { [weak self] in self?.drain() }
    }

    func markTerminal() {
        lock.lock()
        if closed { lock.unlock(); return }
        terminal = true
        dirty = true
        let alreadyScheduled = scheduled
        if !alreadyScheduled { scheduled = true }
        lock.unlock()
        if !alreadyScheduled { queue.async { [weak self] in self?.drain() } }
    }

    private func drain() {
        lock.lock()
        scheduled = false
        let shouldCommit = dirty && !closed
        dirty = false
        if terminal { closed = true }
        lock.unlock()
        if shouldCommit { commit?() }
    }

    /// Overridden/assigned by the caller to perform the actual identity-checked
    /// publication. Must not retain the job strongly.
    var commit: (() -> Void)?

    func close() {
        lock.lock(); closed = true; dirty = false; lock.unlock()
    }
}


/// R20 S05: immutable work captured before a shell command leaves the main
/// actor. The scanner uses this to compare only regular files under a single
/// already-resolved session root. Unknown/inaccessible roots and budget stops
/// are incomplete, never reported as "nothing changed".
struct R20WorkspaceScanSnapshot: Equatable, Sendable {
    struct Item: Equatable, Sendable {
        let relativePath: String
        let size: Int64
        let modifiedNs: Int64
        let fileID: String?
    }
    let generation: UInt64
    let items: Dictionary<String, Item>
    let isComplete: Bool
    let reason: String?
    let truncated: Bool

    init(generation: UInt64, items: Dictionary<String, Item> = [:],
         isComplete: Bool = true, reason: String? = nil, truncated: Bool = false) {
        self.generation = generation
        self.items = items
        self.isComplete = isComplete
        self.reason = reason
        self.truncated = truncated
    }
}

/// Bounds of the off-main scan. One worker traverses one root at a time; no
/// full tree is ever enumerated on the MainActor. A capped or unreadable walk
/// yields an explicit incomplete snapshot for callers to fall back on.
struct R20WorkspaceScanBudget: Equatable, Sendable {
    let maxEntries: Int
    let maxDepth: Int
    static let `default` = R20WorkspaceScanBudget(maxEntries: 20_000, maxDepth: 24)
    init(maxEntries: Int, maxDepth: Int) {
        self.maxEntries = max(1, maxEntries)
        self.maxDepth = max(0, maxDepth)
    }
}

/// Incremental path comparison. Metadata equality uses timestamp in nanoseconds,
/// byte size and filesystem identity: a same-mtime overwrite with new size or
/// a replacement inode is detected. Directory entries are intentionally ignored
/// (as in the previous snapshot). A missing snapshot is not evidence of absence.
struct R20WorkspaceChangeSet: Equatable, Sendable {
    let changed: Set<String>
    let removed: Set<String>
    let isComplete: Bool

    static func compare(before: R20WorkspaceScanSnapshot,
                        after: R20WorkspaceScanSnapshot) -> R20WorkspaceChangeSet {
        guard before.generation == after.generation else {
            return R20WorkspaceChangeSet(changed: [], removed: [], isComplete: false)
        }
        guard before.isComplete, after.isComplete else {
            return R20WorkspaceChangeSet(changed: [], removed: [], isComplete: false)
        }
        var changed = Set<String>()
        var removed = Set<String>()
        for (path, old) in before.items {
            guard let new = after.items[path] else { removed.insert(path); continue }
            if old.modifiedNs != new.modifiedNs || old.size != new.size || old.fileID != new.fileID {
                changed.insert(path)
            }
        }
        for path in after.items.keys where before.items[path] == nil {
            changed.insert(path)
        }
        return R20WorkspaceChangeSet(changed: changed, removed: removed, isComplete: true)
    }
}
