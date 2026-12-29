import Foundation

enum R20FilePreview {
    struct Preview: Sendable {
        let text: String
        let truncated: Bool
        let version: Date?
    }

    /// Caller must hold the FileToolIO lease / coordination for the resolved path.
    static func read(_ url: URL, maxBytes: Int = 32_768, maxLines: Int = 200,
                     cancelled: () -> Bool = { false }) throws -> Preview {
        precondition((1...32_768).contains(maxBytes) && (1...200).contains(maxLines))
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        let before = try url.resourceValues(forKeys: keys)
        guard before.isRegularFile == true else { throw CocoaError(.fileReadUnknown) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        var lines = 0
        while data.count < maxBytes, lines < maxLines {
            if cancelled() { throw CancellationError() }
            guard let chunk = try file.read(upToCount: min(4096, maxBytes - data.count)), !chunk.isEmpty else { break }
            var end = chunk.endIndex
            for index in chunk.indices where chunk[index] == 10 {
                lines += 1
                if lines == maxLines { end = chunk.index(after: index); break }
            }
            data.append(contentsOf: chunk[..<end])
        }
        var uncachedURL = url
        uncachedURL.removeAllCachedResourceValues()
        let after = try uncachedURL.resourceValues(forKeys: keys)
        guard before.contentModificationDate == after.contentModificationDate, before.fileSize == after.fileSize else {
            throw CocoaError(.fileReadUnknown)
        }
        let truncated = (after.fileSize ?? data.count + 1) > data.count
        // A UTF-8 code point may straddle the limit. Drop only the incomplete
        // suffix, never a whole character from a valid complete preview.
        if truncated, String(data: data, encoding: .utf8) == nil {
            for trim in 1...min(3, data.count) {
                if let text = String(data: data.dropLast(trim), encoding: .utf8) {
                    return Preview(text: text, truncated: true, version: after.contentModificationDate)
                }
            }
        }
        return Preview(text: String(decoding: data, as: UTF8.self), truncated: truncated, version: after.contentModificationDate)
    }

    static func firstLine(_ string: String, maxBytes: Int = 1024) -> String {
        let prefix = string.utf8.prefix(maxBytes).prefix { $0 != 10 && $0 != 13 }
        return String(decoding: prefix, as: UTF8.self)
    }
}
