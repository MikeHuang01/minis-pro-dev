import Foundation

/// A single shared, cancellable background read lane. No persistent index and
/// no plaintext cache: edits, sync and external file replacement are read back
/// from Markdown, not from an older projection.
enum R20MemorySearch {
    private static let lane = DispatchQueue(label: "app.minis.memory.read", qos: .utility)
    static let byteLimit = 30 * 1024
    // Conservative provider-independent byte-token ceiling for the UTF-8 text,
    // including our wrappers; account separately for JSON escapes and framing.
    static let tokenLimit = 8_000
    static let chunkSize = 32 * 1024
    private static let scanBytes = 256 * 1024 * 1024
    private static let maxFiles = 4096

    struct Access: Equatable, Sendable {
        let policy: MemoryPolicySnapshot
        let handle: SessionHandle
        let exclusions: Set<String>
        /// For an explicitly authorized ephemeral recall, this carries the
        /// ordinary domain read scope. It is never an ephemeral write target.
        let readDomain: SessionDomain

        var canRecall: Bool {
            guard policy.recallEnabled,
                  handle.domain == (policy.isEphemeral ? .ephemeral : .persistent),
                  readDomain == .persistent else { return false }
            if policy.mode == .recallOnly {
                return policy.isEphemeral && handle.isEphemeral
                    && !policy.longTermWriteEnabled && !policy.allowsPersistentMemoryEditing
            }
            return SessionGenerationStore.shared.isCurrent(handle)
        }
    }

    struct Query: Sendable {
        let includeGlobal: Bool
        let words: [String]

        init(includeGlobal: Bool = true, keywords: String = "") {
            self.includeGlobal = includeGlobal
            var seen = Set<String>()
            words = Self.normalize(keywords).split(whereSeparator: \.isWhitespace)
                .prefix(32).compactMap { word in
                    let value = String(word)
                    return value.utf8.count <= 128 && seen.insert(value).inserted ? value : nil
                }
        }

        fileprivate static func normalize(_ value: String) -> String {
            value.lowercased().precomposedStringWithCanonicalMapping
        }
    }

    final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        func cancel() { lock.lock(); stopped = true; lock.unlock() }
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    }

    static func run<T: Sendable>(_ work: @escaping @Sendable (Cancellation) throws -> T) async throws -> T {
        let stop = Cancellation()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                lane.async {
                    do {
                        try check(stop)
                        continuation.resume(returning: try work(stop))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }, onCancel: { stop.cancel() })
    }

    private static func check(_ stop: Cancellation, _ access: Access? = nil) throws {
        guard !stop.isCancelled, access?.canRecall ?? true else { throw CancellationError() }
    }

    private struct Source {
        let name: String
        let url: URL
        let version: MemoryRepository.FileVersion
    }

    private struct Hit {
        let file: Int
        let start: UInt64
        let end: UInt64
        let firstMatch: UInt64
        let count: Int
        let timestamp: TimeInterval
    }

    private struct Ranked {
        let hit: Hit
        let score: Double

        func beats(_ other: Self) -> Bool {
            if score != other.score { return score > other.score }
            if hit.file != other.hit.file { return hit.file < other.hit.file }
            return hit.start < other.hit.start
        }
    }

    private struct TopHits {
        var heap: [Ranked] = [] // Worst admitted candidate at the root.
        mutating func insert(_ rank: Ranked) {
            if heap.count < 60 {
                heap.append(rank)
                var child = heap.count - 1
                while child > 0 {
                    let parent = (child - 1) / 2
                    guard heap[parent].beats(heap[child]) else { break }
                    heap.swapAt(parent, child)
                    child = parent
                }
                return
            }
            guard rank.beats(heap[0]) else { return }
            heap[0] = rank
            var parent = 0
            while parent * 2 + 1 < heap.count {
                var child = parent * 2 + 1
                if child + 1 < heap.count, heap[child].beats(heap[child + 1]) { child += 1 }
                guard heap[parent].beats(heap[child]) else { break }
                heap.swapAt(parent, child)
                parent = child
            }
        }
    }

    static func toolOutput(directory: URL, access: Access, query: Query, stop: Cancellation) throws -> String {
        try check(stop, access)
        var sources: [Source] = []
        var sourceLimitReached = false
        if let iter = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) {
            for case let url as URL in iter {
                try check(stop, access)
                let name = url.lastPathComponent
                guard url.pathExtension == "md", name != "SOUL.md", !access.exclusions.contains(name),
                      query.includeGlobal || name != "GLOBAL.md",
                      let version = try? MemoryRepository.fileVersion(url), version.size > 0 else { continue }
                if sources.count == maxFiles { sourceLimitReached = true; break }
                sources.append(Source(name: name, url: url, version: version))
            }
        }
        sources.sort {
            if $0.name == "GLOBAL.md" || $1.name == "GLOBAL.md" { return $0.name == "GLOBAL.md" && $1.name != "GLOBAL.md" }
            return $0.name > $1.name
        }
        let globalNote = access.policy.longTermWriteEnabled && query.includeGlobal && !access.exclusions.contains("GLOBAL.md")
            && !sources.contains { $0.name == "GLOBAL.md" }
            ? "[GLOBAL.md is empty or unavailable.]\n\n" : ""
        guard !sources.isEmpty else { return globalNote + "No permitted memory files found." }

        if query.words.isEmpty {
            var text = Budget(head: globalNote)
            var lines = 500
            for source in sources {
                try check(stop, access)
                let snippet = try readPreview(source, stop: stop, access: access, maxLines: lines)
                guard !snippet.text.isEmpty else { continue }
                if !text.append(header: "[\(source.name)]\n", body: snippet.text, clipped: snippet.truncated) || lines <= 0 {
                    return text.finish("[Preview limited; use keywords to narrow the search.]")
                }
                lines -= snippet.lines
            }
            return text.finish(sourceLimitReached ? "[File scan limited.]" : "")
        }

        var minTime = Double.infinity, maxTime = -Double.infinity
        var matching = 0, scanned = 0, partial = sourceLimitReached
        var remaining = scanBytes
        var scannedSources: [(index: Int, bytes: Int)] = []
        for (index, source) in sources.enumerated() {
            guard remaining > 0 else { partial = true; break }
            let bytes = min(remaining, source.version.size)
            let complete = try scan(source, index: index, byteLimit: bytes, access: access, words: query.words, stop: stop) { hit in
                scanned += 1
                guard hit.count > 0 else { return }
                matching += 1
                minTime = min(minTime, hit.timestamp)
                maxTime = max(maxTime, hit.timestamp)
            }
            if complete { scannedSources.append((index, bytes)) } else { partial = true }
            remaining -= bytes
            if bytes != source.version.size { partial = true }
        }
        guard matching > 0 else {
            return globalNote + "No matches found (scanned \(scanned) memory entries)." + (partial ? " [Scan limited or files unavailable.]" : "")
        }

        var top = TopHits()
        for file in scannedSources {
            let complete = try scan(sources[file.index], index: file.index, byteLimit: file.bytes, access: access, words: query.words, stop: stop) { hit in
                guard hit.count > 0 else { return }
                let confidence = Double(hit.count) / Double(query.words.count)
                let recency = maxTime > minTime ? (hit.timestamp - minTime) / (maxTime - minTime) : 1
                top.insert(Ranked(hit: hit, score: (confidence + recency) / 2))
            }
            if !complete { partial = true }
        }

        let summary = "Found \(matching) matches (scanned \(scanned) entries), ranked by keyword confidence and relative recency."
        var output = Budget(head: globalNote + summary + "\n\n")
        var shown = 0
        for rank in top.heap.sorted(by: { $0.beats($1) }) {
            let hit = rank.hit
            let source = sources[hit.file]
            let snippetStart = hit.firstMatch > hit.start + 2_048 ? hit.firstMatch : hit.start
            let snippet = try readPreview(source, stop: stop, access: access, offset: snippetStart, end: hit.end, maxLines: 200)
            guard !snippet.text.isEmpty else { partial = true; continue }
            let label = "[score: \(String(format: "%.2f", rank.score)) | confidence: \(hit.count)/\(query.words.count) | \(source.name)]\n"
            shown += 1
            if !output.append(header: label, body: (snippetStart > hit.start ? "…\n" : "") + snippet.text, clipped: snippet.truncated) { break }
        }
        try check(stop, access)
        return output.finish(shown < matching || partial ? "[Showing up to \(shown) selected matches; refine keywords for more.\(partial ? " Scan limited or a file changed." : "")]" : "")
    }

    private static func scan(_ source: Source, index: Int, byteLimit: Int, access: Access, words: [String], stop: Cancellation,
                             visit: (Hit) -> Void) throws -> Bool {
        guard (try? MemoryRepository.fileVersion(source.url)) == source.version,
              let file = try? FileHandle(forReadingFrom: source.url) else { return false }
        defer { try? file.close() }
        let calendar = Calendar(identifier: .gregorian)
        let day = String(source.name.dropLast(3))
        let fallback = R20DailyMemory.dateFields(day).flatMap { calendar.date(from: $0) } ?? .distantPast
        var timestamp = fallback
        var position: UInt64 = 0, lineStart: UInt64 = 0, blockStart: UInt64 = 0
        var linePrefix = Data()
        var overlap = Data()
        var seen: UInt32 = 0
        var firstMatch: UInt64 = 0

        func flush(at end: UInt64) {
            guard end > blockStart else { return }
            visit(Hit(file: index, start: blockStart, end: end, firstMatch: firstMatch,
                      count: seen.nonzeroBitCount, timestamp: timestamp.timeIntervalSince1970))
        }
        func match(_ bytes: Data, offset: UInt64) {
            guard seen.nonzeroBitCount < words.count else { return }
            var window = overlap
            window.append(bytes)
            let lower = Query.normalize(decodeWindow(window))
            for (i, word) in words.enumerated() where seen & (1 << i) == 0 {
                guard let match = lower.range(of: word) else { continue }
                if seen == 0 {
                    let approximate = max(0, lower[..<match.lowerBound].utf8.count - 256)
                    firstMatch = offset - min(offset, UInt64(overlap.count)) + UInt64(approximate)
                }
                seen |= 1 << i
            }
            overlap = window.suffix(512)
        }
        func accept(_ bytes: Data, offset: UInt64, endsLine: Bool) {
            // Hold only a potential header; long lines are scanned a chunk at
            // a time, including their tails. Overlap handles chunk-split words.
            if linePrefix.count <= R20DailyMemory.maxHeaderBytes {
                if linePrefix.count + bytes.count <= R20DailyMemory.maxHeaderBytes {
                    linePrefix.append(bytes)
                    guard endsLine else { return }
                    if let marker = R20DailyMemory.header(in: linePrefix) {
                        flush(at: lineStart)
                        blockStart = lineStart
                        timestamp = fallback
                        if case .dated(_, let fields) = marker { timestamp = calendar.date(from: fields) ?? fallback }
                        seen = 0
                        firstMatch = lineStart
                    }
                    match(linePrefix, offset: lineStart)
                    linePrefix.removeAll(keepingCapacity: true)
                } else {
                    match(linePrefix, offset: lineStart)
                    linePrefix = Data(repeating: 0, count: R20DailyMemory.maxHeaderBytes + 1)
                    match(bytes, offset: offset)
                }
            } else {
                match(bytes, offset: offset)
            }
            if endsLine {
                overlap.removeAll(keepingCapacity: true)
                linePrefix.removeAll(keepingCapacity: true)
                lineStart = offset + UInt64(bytes.count) + 1
            }
        }

        while position < UInt64(byteLimit) {
            try check(stop, access)
            let count = min(chunkSize, byteLimit - Int(position))
            guard let data = try? file.read(upToCount: count), !data.isEmpty else { return false }
            var start = data.startIndex
            while let newline = data[start...].firstIndex(of: 10) {
                accept(data[start..<newline], offset: position + UInt64(start), endsLine: true)
                start = newline + 1
            }
            if start < data.endIndex { accept(data[start...], offset: position + UInt64(start), endsLine: false) }
            position += UInt64(data.count)
        }
        // Header or body at EOF without a terminating newline.
        if !linePrefix.isEmpty, linePrefix.count <= R20DailyMemory.maxHeaderBytes {
            accept(Data(), offset: position, endsLine: true)
        }
        flush(at: position)
        return (try? MemoryRepository.fileVersion(source.url)) == source.version
    }

    private static func decodeWindow(_ bytes: Data) -> String {
        var slice = bytes.drop(while: { $0 & 0xC0 == 0x80 })
        // Peel only an incomplete terminal scalar; invalid interior bytes
        // are represented by the replacement character, never raw UTF-8.
        if let lead = slice.lastIndex(where: { $0 & 0xC0 != 0x80 }) {
            let byte = slice[lead]
            let width = byte < 0x80 ? 1 : byte < 0xE0 ? 2 : byte < 0xF0 ? 3 : 4
            if slice.endIndex - lead < width { slice = slice[..<lead] }
        }
        return String(decoding: slice, as: UTF8.self)
    }

    private static func readPreview(_ source: Source, stop: Cancellation, access: Access, offset: UInt64 = 0,
                                    end: UInt64? = nil, maxLines: Int) throws -> (text: String, lines: Int, truncated: Bool) {
        try check(stop, access)
        guard (try? MemoryRepository.fileVersion(source.url)) == source.version,
              let file = try? FileHandle(forReadingFrom: source.url) else { return ("", 0, true) }
        defer { try? file.close() }
        let endpoint = min(end ?? UInt64(source.version.size), UInt64(source.version.size))
        guard endpoint > offset else { return ("", 0, false) }
        do {
            try file.seek(toOffset: offset)
            let cap = min(byteLimit, Int(endpoint - offset))
            let bytes = try file.read(upToCount: cap) ?? Data()
            try check(stop, access)
            guard (try? MemoryRepository.fileVersion(source.url)) == source.version else { return ("", 0, true) }
            var lines = 1
            let prefix = bytes.prefix { byte in
                if byte == 10 { lines += 1 }
                return lines <= maxLines
            }
            return (decodeWindow(prefix), min(lines, maxLines), UInt64(prefix.count) < endpoint - offset)
        } catch is CancellationError { throw CancellationError() }
        catch { return ("", 0, true) }
    }

    private struct Budget {
        var text: String
        var clipped = false
        init(head: String) { text = head }

        mutating func append(header: String, body: String, clipped sourceClipped: Bool) -> Bool {
            let prefix = text + header
            let tail = "\n\n"
            var cost = Self.cost(prefix + tail) + 256
            var bytes = prefix.utf8.count + tail.utf8.count + 256
            guard cost < tokenLimit, bytes < byteLimit else { clipped = true; return false }
            var selected = ""
            for character in body {
                let piece = String(character)
                let nextCost = Self.cost(piece)
                let nextBytes = piece.utf8.count
                guard cost + nextCost <= tokenLimit, bytes + nextBytes <= byteLimit else { clipped = true; break }
                selected.append(character)
                cost += nextCost
                bytes += nextBytes
            }
            let wasClipped = sourceClipped || clipped
            text = prefix + selected + (wasClipped ? "\n[…]" : "") + tail
            return !clipped
        }

        static func cost(_ value: String) -> Int {
            value.utf8.reduce(0) { $0 + ($1 < 32 ? 6 : $1 == 34 || $1 == 92 ? 2 : 1) }
        }

        func finish(_ footer: String) -> String {
            let suffix = !footer.isEmpty ? footer : clipped ? "[Output limited; refine keywords.]" : ""
            let value = text + suffix
            guard Self.cost(value) + 64 <= tokenLimit, value.utf8.count <= byteLimit else { return "[Memory output limited; refine keywords.]" }
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
