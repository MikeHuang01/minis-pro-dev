import Foundation

/// The externally editable Markdown stays the source of truth. Recognize only
/// our exact headers; an ordinary HTML comment belongs to the body.
enum R20DailyMemory {
    struct WireEntry: Codable, Sendable {
        let timestamp: String
        let content: String
        /// Older peers keep using timestamp/content. New peers preserve the
        /// original header, CRLFs, spacing and free-form material byte for byte.
        let raw: String?

        init(timestamp: String, content: String, raw: String? = nil) {
            self.timestamp = timestamp
            self.content = content
            self.raw = raw
        }
    }

    enum Header {
        case dated(String, DateComponents)
        case unheaded
    }

    /// An additional remote preamble must remain a distinct block on disk so
    /// the next sync sees its original identity instead of appending it again.
    static let unheadedBoundary = "<!-- minis-memory-unheaded -->"
    static let maxHeaderBytes = 64

    /// Document slices deliberately use byte ranges, not Swift's Character
    /// ranges (CRLF is one grapheme, and a giant line need not be decoded).
    struct Block {
        let start: Int
        let bodyStart: Int
        let end: Int
        let timestamp: String
        let header: Header?
    }

    static func validDay(_ value: String) -> Bool {
        value.utf8.count == 10 && value.utf8.prefix(10).filter { $0 == 45 }.count == 2
            && dateFields(value) != nil
    }

    static func dateFields(_ value: String) -> DateComponents? {
        let bytes = Array(value.utf8)
        guard [10, 16, 19].contains(bytes.count), bytes[4] == bytes[7], [45, 47].contains(bytes[4]) else { return nil }
        func number(_ r: Range<Int>) -> Int? {
            var n = 0
            for byte in bytes[r] {
                guard byte >= 48, byte <= 57 else { return nil }
                n = n * 10 + Int(byte - 48)
            }
            return n
        }
        guard let year = number(0..<4), year > 0, let month = number(5..<7), (1...12).contains(month),
              let day = number(8..<10) else { return nil }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let maxDay = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
        guard (1...maxDay).contains(day) else { return nil }
        var fields = DateComponents(year: year, month: month, day: day, hour: 0, minute: 0, second: 0)
        if bytes.count > 10 {
            guard [32, 84].contains(bytes[10]), bytes[13] == 58,
                  let hour = number(11..<13), hour < 24,
                  let minute = number(14..<16), minute < 60 else { return nil }
            fields.hour = hour
            fields.minute = minute
        }
        if bytes.count == 19 {
            guard bytes[16] == 58, let second = number(17..<19), second < 60 else { return nil }
            fields.second = second
        }
        return fields
    }

    static func header(in line: Data) -> Header? {
        guard line.count <= maxHeaderBytes, line.first == 60,
              let decoded = String(data: line, encoding: .utf8) else { return nil }
        let text = decoded.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        if text == unheadedBoundary { return .unheaded }
        guard text.hasPrefix("<!-- ") else { return nil }
        let afterPrefix = text.dropFirst(5)
        guard afterPrefix.hasSuffix(" -->"), afterPrefix.count > 4 else { return nil }
        let value = String(afterPrefix.dropLast(4))
        guard let fields = dateFields(value) else { return nil }
        return .dated(value, fields)
    }

    static func blocks(in data: Data) -> [Block] {
        var result: [Block] = []
        var start = 0, bodyStart = 0, lineStart = 0
        var marker: Header? = nil
        while lineStart < data.count {
            let newline = data[lineStart...].firstIndex(of: 10)
            let next = newline.map { $0 + 1 } ?? data.count
            if next - lineStart <= maxHeaderBytes, let newMarker = header(in: data[lineStart..<next]) {
                if lineStart > start {
                    let timestamp: String
                    if case .dated(let value, _)? = marker { timestamp = value } else { timestamp = "" }
                    result.append(Block(start: start, bodyStart: bodyStart, end: lineStart, timestamp: timestamp, header: marker))
                }
                start = lineStart
                bodyStart = next
                marker = newMarker
            }
            lineStart = next
        }
        if start < data.count {
            let timestamp: String
            if case .dated(let value, _)? = marker { timestamp = value } else { timestamp = "" }
            result.append(Block(start: start, bodyStart: bodyStart, end: data.count, timestamp: timestamp, header: marker))
        }
        return result
    }

    static func wireEntries(from text: String) -> [WireEntry] {
        let bytes = Data(text.utf8)
        return blocks(in: bytes).map { block in
            WireEntry(timestamp: block.timestamp,
                      content: String(decoding: bytes[block.bodyStart..<block.end], as: UTF8.self),
                      raw: String(decoding: bytes[block.start..<block.end], as: UTF8.self))
        }
    }

    private struct Identity: Hashable {
        let timestamp: String
        let body: Data

        init(_ entry: WireEntry) {
            timestamp = entry.timestamp
            // Line terminators between blocks are framing, not characters of
            // the last line. Keep every other body byte (including indentation,
            // internal newlines and spaces). Data equality avoids Swift String's
            // Unicode canonical-equivalence collapsing different on-disk bytes.
            let bytes = Data(entry.content.utf8)
            let end = bytes.lastIndex(where: { $0 != 10 && $0 != 13 }).map { $0 + 1 } ?? 0
            body = bytes.prefix(end)
        }
    }

    static func canonical(_ entry: WireEntry) -> WireEntry {
        if let raw = entry.raw, let parsed = wireEntries(from: raw).first { return parsed }
        if !entry.timestamp.isEmpty, dateFields(entry.timestamp) != nil {
            let raw = "<!-- \(entry.timestamp) -->\n\(entry.content)"
            return WireEntry(timestamp: entry.timestamp, content: entry.content, raw: raw)
        }
        let raw = unheadedBoundary + "\n" + entry.content
        return WireEntry(timestamp: "", content: entry.content, raw: raw)
    }

    static func merging(local: String, incoming: [WireEntry]) -> String? {
        let current = wireEntries(from: local)
        var seen = Set(current.map(Identity.init))
        var additions: [WireEntry] = []
        for wire in incoming {
            let entry = canonical(wire)
            if seen.insert(Identity(entry)).inserted {
                additions.append(entry)
            }
        }
        guard !additions.isEmpty else { return nil }

        var merged = local // Never reserialize or collapse local entries.
        for entry in additions {
            if !merged.isEmpty, merged.utf8.last != 10 { merged += "\n" }
            // A remote free-form preamble is not a header. When appended to
            // another document it needs framing, or it becomes part of the
            // preceding dated body and every subsequent sync appends it again.
            let raw = entry.raw ?? entry.content
            if !merged.isEmpty, entry.timestamp.isEmpty,
               !raw.hasPrefix(unheadedBoundary + "\n"),
               !raw.hasPrefix(unheadedBoundary + "\r\n"), raw != unheadedBoundary {
                merged += unheadedBoundary + "\n"
            }
            merged += raw
        }
        return merged
    }
}
