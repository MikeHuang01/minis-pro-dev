import Foundation

/// Serialized access to the ordinary Markdown memory store. Temporary session
/// memory must never call this repository; it has no persistent-domain URL.
final class MemoryRepository: @unchecked Sendable {
    static let shared = MemoryRepository()
    private let lock = NSLock()
    private init() {}

    enum Error: Swift.Error {
        case invalidDateKey
        case readFailed
        case cancelled
        case stalePolicy
        case writeFailed
    }

    struct FileVersion: Equatable, Sendable {
        let size: Int
        let modificationTime: TimeInterval
        let system: UInt64
        let file: UInt64
    }

    static func fileVersion(_ url: URL) throws -> FileVersion {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = (attributes[.size] as? NSNumber)?.intValue,
              let date = attributes[.modificationDate] as? Date else { throw Error.readFailed }
        let system = (attributes[.systemNumber] as? NSNumber)?.uint64Value ?? 0
        let file = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return FileVersion(size: size, modificationTime: date.timeIntervalSince1970, system: system, file: file)
    }

    /// Merge a remote daily record without reserializing local bytes. A false
    /// result means the value-set was already present; no mtime or upload mark
    /// should be produced by the caller.
    @discardableResult
    func mergeDaily(at url: URL,
                    dateKey: String? = nil,
                    incoming: [R20DailyMemory.WireEntry],
                    validate: (() -> Bool)? = nil) throws -> Bool {
        if let dateKey, !R20DailyMemory.validDay(dateKey) { throw Error.invalidDateKey }
        lock.lock()
        defer { lock.unlock() }
        if let validate, !validate() { throw Error.stalePolicy }
        let fm = FileManager.default
        let old: String
        if fm.fileExists(atPath: url.path) {
            do { old = try String(contentsOf: url, encoding: .utf8) }
            catch { throw Error.readFailed }
        } else {
            old = ""
        }
        if let validate, !validate() { throw Error.stalePolicy }
        guard let merged = R20DailyMemory.merging(local: old, incoming: incoming) else { return false }
        if let validate, !validate() { throw Error.stalePolicy }
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let staging = url.deletingLastPathComponent().appendingPathComponent(".r20-memory-\(UUID().uuidString).tmp")
            defer { try? fm.removeItem(at: staging) }
            try Data(merged.utf8).write(to: staging, options: [.atomic])
            if let validate, !validate() { throw Error.stalePolicy }
            // replaceItem is used only after staging is complete. Some App
            // Group providers reject replaceItem on a missing destination, so
            // retain a safe rename fallback for first creation.
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: staging, backupItemName: nil, options: [])
            } else {
                try fm.moveItem(at: staging, to: url)
            }
            return true
        } catch let error as Error { throw error }
        catch { throw Error.writeFailed }
    }

    func read(at url: URL) throws -> String {
        lock.lock(); defer { lock.unlock() }
        do { return try String(contentsOf: url, encoding: .utf8) }
        catch { throw Error.readFailed }
    }

    @discardableResult
    func prepend(_ entry: String, to url: URL, validate: () -> Bool) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard validate() else { throw Error.stalePolicy }
        let old: Data
        if FileManager.default.fileExists(atPath: url.path) {
            do { old = try Data(contentsOf: url) } catch { throw Error.readFailed }
        } else { old = Data() }
        guard validate() else { throw Error.stalePolicy }
        var bytes = Data(entry.utf8)
        bytes.append(old)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url, options: [.atomic])
        } catch { throw Error.writeFailed }
        return true
    }
}
