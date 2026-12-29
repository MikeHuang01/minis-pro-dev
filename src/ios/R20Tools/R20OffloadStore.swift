import Foundation

actor R20OffloadStore {
    static let shared = R20OffloadStore()

    struct Source: Sendable {
        let owner: SessionHandle
        let batch: BatchKey?
        let messageID: String
        let slot: Int
    }

    enum Kind: String, Sendable { case input, output, image }
    struct Artifact: Sendable {
        let source: Source
        let kind: Kind
        let version: UUID
        let url: URL
        let byteCount: Int
    }

    enum Failure: Error { case stale, unsupportedDomain }
    private let write: @Sendable (Data, URL) throws -> Void

    init(write: @escaping @Sendable (Data, URL) throws -> Void = { data, url in
        try data.write(to: url, options: [.atomic])
    }) {
        self.write = write
    }

    func put(source: Source, kind: Kind, directory: URL, text: String) throws -> Artifact {
        try put(source: source, kind: kind, directory: directory, bytes: Data(text.utf8), mime: nil)
    }

    func put(source: Source, kind: Kind, directory: URL, bytes: Data, mime: String?) throws -> Artifact {
        guard !source.owner.isEphemeral else { throw Failure.unsupportedDomain }
        guard SessionGenerationStore.shared.isCurrent(source.owner) else { throw Failure.stale }
        try Task.checkCancellation()
        let version = UUID()
        let ext: String
        switch mime {
        case "image/png": ext = "png"
        case "image/jpeg": ext = "jpg"
        case "image/gif": ext = "gif"
        case "image/webp": ext = "webp"
        default: ext = kind == .image ? "bin" : "txt"
        }
        let url = directory.appendingPathComponent("r20-\(kind.rawValue)-\(version.uuidString).\(ext)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try write(bytes, url)
            try Task.checkCancellation()
            guard SessionGenerationStore.shared.isCurrent(source.owner) else { throw Failure.stale }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        return Artifact(source: source, kind: kind, version: version, url: url, byteCount: bytes.count)
    }

    func discard(_ artifact: Artifact) {
        try? FileManager.default.removeItem(at: artifact.url)
    }
}
