import Foundation
import Darwin
import zlib

/// Metadata only. An archive member name is never resolved as a URL or used for I/O.
/// ZIP payloads are never read. For gzip the output is consumed in bounded chunks.
enum ArchivePreviewReader {
    struct Item: Identifiable, Sendable {
        let id: Int
        let path: String
        let directory: Bool
        let size: Int64?
    }
    struct Listing: Sendable {
        var items: [Item] = []
        var total: Int?
        var damaged = false
        var limited = false
    }
    enum Failure: Error { case invalid, limit }
    static let rowLimit = 1000
    private static let metadataLimit = 4 * 1024 * 1024
    private static let inflateLimit = 128 * 1024 * 1024

    static func supports(_ name: String) -> Bool {
        let lower = name.lowercased()
        return [".zip", ".jar", ".apk", ".aar", ".tar", ".tar.gz", ".tgz"].contains { lower.hasSuffix($0) }
    }

    static func read(_ url: URL) throws -> Listing {
        guard url.isFileURL, supports(url.lastPathComponent) else { throw Failure.invalid }
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        }
        guard fd >= 0 else { throw Failure.invalid }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              let length = Int(exactly: info.st_size), length > 0 else { throw Failure.invalid }
        var listing = Listing()
        let name = url.lastPathComponent.lowercased()
        do {
            if name.hasSuffix(".tar.gz") || name.hasSuffix(".tgz") {
                // Gzip headers and empty concatenated streams can consume input
                // without producing any bytes. Cap both sides independently.
                guard length <= 256 * 1024 * 1024 else { throw Failure.limit }
                guard try bytes(file, at: 0, count: 2) == [0x1f, 0x8b] else { throw Failure.invalid }
                try file.seek(toOffset: 0)
                // gzdopen takes ownership of the duplicate, not FileHandle's fd.
                let copy = dup(fd)
                guard copy >= 0 else { throw Failure.invalid }
                guard let stream = gzdopen(copy, "rb") else { Darwin.close(copy); throw Failure.invalid }
                defer { gzclose(stream) }
                var budget = inflateLimit
                func consume(_ count: Int) throws -> [UInt8] {
                    try Task.checkCancellation()
                    guard count <= budget else { throw Failure.limit }
                    budget -= count
                    if count == 0 { return [] }
                    var buffer = [UInt8](repeating: 0, count: count)
                    let n = buffer.withUnsafeMutableBytes { gzread(stream, $0.baseAddress, uInt(count)) }
                    guard n == count else { throw Failure.invalid }
                    return buffer
                }
                try tar(&listing, read: consume, skip: { count in
                    var left = count
                    while left > 0 {
                        let step = min(65536, left)
                        _ = try consume(step)
                        left -= step
                    }
                })
            } else if name.hasSuffix(".tar") {
                var offset = 0
                try tar(&listing, read: { count in
                    guard count <= length - offset else { throw Failure.invalid }
                    let block = try bytes(file, at: offset, count: count)
                    offset += count
                    return block
                }, skip: { count in
                    guard count <= length - offset else { throw Failure.invalid }
                    offset += count
                })
            } else {
                try zip(file, length: length, listing: &listing)
            }
        } catch Failure.limit {
            listing.limited = true
        } catch {
            if error is CancellationError || listing.items.isEmpty { throw error }
            listing.damaged = true
        }
        return listing
    }

    private static func bytes(_ file: FileHandle, at offset: Int, count: Int) throws -> [UInt8] {
        if count == 0 { return [] }
        try file.seek(toOffset: UInt64(offset))
        guard let data = try file.read(upToCount: count), data.count == count else { throw Failure.invalid }
        return Array(data)
    }

    /// Read little-endian fields only within a checked header, including ZIP64.
    private static func number(_ data: [UInt8], _ offset: Int, _ count: Int) throws -> Int {
        guard offset >= 0, offset <= data.count - count else { throw Failure.invalid }
        let value = data[offset..<(offset + count)].reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard let result = Int(exactly: value) else { throw Failure.invalid }
        return result
    }

    private static func label(_ raw: ArraySlice<UInt8>) throws -> String {
        guard !raw.isEmpty, raw.count <= 4096 else { throw raw.isEmpty ? Failure.invalid : Failure.limit }
        // Keep long paths intact, but don't let controls change the surrounding row.
        let name = String(decoding: raw, as: UTF8.self)
        return name.components(separatedBy: .controlCharacters).joined(separator: "�")
    }

    private static func zip(_ file: FileHandle, length: Int, listing: inout Listing) throws {
        guard length >= 22 else { throw Failure.invalid }
        let start = max(0, length - 65535 - 22)
        let tail = try bytes(file, at: start, count: length - start)
        var eocd: Int?
        for i in Swift.stride(from: tail.count - 22, through: 0, by: -1) {
            guard tail[i] == 0x50, tail[i+1] == 0x4b, tail[i+2] == 5, tail[i+3] == 6 else { continue }
            let commentLength = try number(tail, i + 20, 2)
            guard commentLength == tail.count - i - 22 else { continue }
            eocd = i
            break
        }
        guard let end = eocd, try number(tail, end + 4, 4) == 0,
              try number(tail, end + 8, 2) == number(tail, end + 10, 2) else { throw Failure.invalid }
        var total = try number(tail, end + 10, 2)
        var size = try number(tail, end + 12, 4)
        var offset: Int = try number(tail, end + 16, 4)
        var boundary = start + end
        if total == 0xffff || size == 0xffffffff || offset == 0xffffffff {
            guard boundary >= 20 else { throw Failure.invalid }
            let locator = try bytes(file, at: boundary - 20, count: 20)
            let position = try number(locator, 8, 8)
            guard try number(locator, 0, 4) == 0x07064b50, try number(locator, 4, 4) == 0,
                  try number(locator, 16, 4) == 1, position <= boundary - 76 else { throw Failure.invalid }
            let record = try bytes(file, at: position, count: 56)
            guard try number(record, 0, 4) == 0x06064b50, try number(record, 12, 8) == 0,
                  try number(record, 24, 8) == number(record, 32, 8) else { throw Failure.invalid }
            total = try number(record, 32, 8)
            size = try number(record, 40, 8)
            offset = try number(record, 48, 8)
            boundary = position
        }
        guard offset <= boundary, size <= boundary - offset, total <= size / 46,
              total > 0 || size == 0 else { throw Failure.invalid }
        let limit: Int = offset + size
        listing.total = total
        listing.limited = total > rowLimit
        var budget = metadataLimit
        for index in 0..<min(total, rowLimit) {
            try Task.checkCancellation()
            guard limit - offset >= 46 else { throw Failure.invalid }
            let header = try bytes(file, at: offset, count: 46)
            guard try number(header, 0, 4) == 0x02014b50 else { throw Failure.invalid }
            let nameLength = try number(header, 28, 2)
            let extraLength = try number(header, 30, 2)
            let stride = try 46 + nameLength + extraLength + number(header, 32, 2)
            guard stride <= limit - offset else { throw Failure.invalid }
            guard nameLength <= 4096, nameLength <= budget else { throw Failure.limit }
            budget -= nameLength
            let raw = try bytes(file, at: offset + 46, count: nameLength)
            let path = try label(raw[...])
            let sizeField = try number(header, 24, 4)
            var expanded: Int? = sizeField
            if sizeField == 0xffffffff {
                guard extraLength <= budget else { throw Failure.limit }
                budget -= extraLength
                let extra = try bytes(file, at: offset + 46 + nameLength, count: extraLength)
                expanded = nil
                var i = 0
                while i <= extra.count - 4 {
                    let field = try number(extra, i, 2)
                    let width = try number(extra, i + 2, 2)
                    guard width <= extra.count - i - 4 else { throw Failure.invalid }
                    if field == 1, width >= 8 { expanded = try number(extra, i + 4, 8); break }
                    i += 4 + width
                }
                if expanded == nil { listing.damaged = true }
            }
            listing.items.append(Item(id: index, path: path, directory: path.hasSuffix("/") || header[38] & 0x10 != 0,
                                      size: expanded.map { Int64($0) }))
            offset += stride
        }
    }

    private static func tarNumber(_ field: ArraySlice<UInt8>) throws -> Int {
        if field.first == 0x80 { // GNU base-256, positive size
            var result = 0
            for byte in field.dropFirst() {
                guard result <= Int.max >> 8 else { throw Failure.invalid }
                result = (result << 8) | Int(byte)
            }
            return result
        }
        let digits = field.drop(while: { $0 == 32 }).prefix(while: { $0 != 0 && $0 != 32 })
        guard !digits.isEmpty, digits.allSatisfy({ (48...55).contains($0) }),
              let value = Int(String(decoding: digits, as: UTF8.self), radix: 8) else { throw Failure.invalid }
        return value
    }

    private static func tar(_ listing: inout Listing, read: (Int) throws -> [UInt8], skip: (Int) throws -> Void) throws {
        var nextName: String?
        var nextSize: Int?
        var budget = metadataLimit
        while true {
            try Task.checkCancellation()
            let header = try read(512)
            if header.allSatisfy({ $0 == 0 }) {
                guard try read(512).allSatisfy({ $0 == 0 }) else { throw Failure.invalid }
                listing.total = listing.items.count
                return
            }
            guard listing.items.count < rowLimit, budget >= 512 else { throw Failure.limit }
            budget -= 512
            let checksum = try tarNumber(header[148..<156])
            var actual = 0
            for i in header.indices { actual += (148..<156).contains(i) ? 32 : Int(header[i]) }
            guard actual == checksum else { throw Failure.invalid }
            let type = header[156]
            let metadata = type == 120 || type == 103 || type == 76 || type == 75 // x,g,L,K
            var size = try tarNumber(header[124..<136])
            if !metadata, let override = nextSize { size = override }
            guard size <= Int.max - 511 else { throw Failure.invalid }
            let padded = (size + 511) / 512 * 512
            if metadata {
                guard size <= min(65536, budget) else { throw Failure.limit }
                budget -= size
                let data = try read(size)
                try skip(padded - size)
                if type == 76 { nextName = try label(data.prefix(while: { $0 != 0 })) }
                if type == 120 {
                    // PAX uses byte lengths, not character lengths or newline-delimited paths.
                    var i = 0
                    while i < data.count {
                        guard let space = data[i...].firstIndex(of: 32), space - i <= 8,
                              let n = Int(String(decoding: data[i..<space], as: UTF8.self)),
                              n > space - i + 2, n <= data.count - i, data[i+n-1] == 10 else { throw Failure.invalid }
                        let pair = data[(space+1)..<(i+n-1)]
                        if pair.starts(with: "path=".utf8) { nextName = try label(pair.dropFirst(5)) }
                        if pair.starts(with: "size=".utf8) {
                            guard let value = Int(String(decoding: pair.dropFirst(5), as: UTF8.self)), value >= 0 else { throw Failure.invalid }
                            nextSize = value
                        }
                        i += n
                    }
                }
                continue
            }
            var path = try nextName ?? label(header[0..<100].prefix(while: { $0 != 0 }))
            if nextName == nil, header[257..<263].elementsEqual("ustar\0".utf8), header[345] != 0 {
                path = try label(header[345..<500].prefix(while: { $0 != 0 })) + "/" + path
            }
            nextName = nil
            nextSize = nil
            listing.items.append(Item(id: listing.items.count, path: path, directory: type == 53 || path.hasSuffix("/"), size: Int64(size)))
            try skip(padded)
        }
    }
}

// MARK: - Preview UI
import SwiftUI

struct ArchivePreview: View {
    let url: URL
    @State private var listing: ArchivePreviewReader.Listing?
    @State private var failed = false

    static func supports(_ name: String) -> Bool { ArchivePreviewReader.supports(name) }

    var body: some View {
        Group {
            if let listing {
                List {
                    if listing.damaged {
                        Text(AppLocalized("The archive is damaged. The list may be incomplete."))
                            .foregroundColor(.orange).font(.footnote)
                    } else if listing.limited {
                        if let total = listing.total {
                            Text(String(format: AppLocalized("Showing the first %lld items of %@"), Int64(listing.items.count), total.formatted()))
                                .font(.footnote).foregroundColor(.secondary)
                        } else {
                            Text(AppLocalized("Preview limit reached. The list may be incomplete."))
                                .font(.footnote).foregroundColor(.secondary)
                        }
                    } else if listing.items.isEmpty {
                        Text(AppLocalized("Empty archive")).foregroundColor(.secondary)
                    }
                    ForEach(listing.items) { item in
                        HStack(spacing: 10) {
                            Image(systemName: item.directory ? "folder" : "doc")
                                .foregroundColor(.accentColor).frame(width: 24).accessibilityHidden(true)
                            Text(verbatim: item.path).font(.subheadline).lineLimit(3).truncationMode(.middle)
                                .textSelection(.enabled)
                            Spacer(minLength: 4)
                            if !item.directory, let size = item.size {
                                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                    .font(.caption).foregroundColor(.secondary).fixedSize()
                            }
                        }
                    }
                }
                .listStyle(.plain)
            } else if failed {
                Text(AppLocalized("Failed to read archive")).foregroundColor(.secondary)
            } else {
                ProgressView(AppLocalized("Reading archive…"))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            failed = false
            listing = nil
            let source = url
            let worker = Task.detached(priority: .userInitiated) {
                try ArchivePreviewReader.read(source)
            }
            let result = await withTaskCancellationHandler(operation: { await worker.result }, onCancel: { worker.cancel() })
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let value): listing = value
            case .failure: failed = true
            }
        }
    }
}

typealias ArchivePreviewView = ArchivePreview
