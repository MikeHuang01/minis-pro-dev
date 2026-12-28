import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// [R19.6 P6] Extension-local concurrency bound for JPEG re-encodes. The
/// MinisShare target does not link HeavyResourceScheduler/ThumbnailCache, so
/// this mirrors the shared bounded-decode rule locally: off-main, at most two
/// encoders, max 2560 px long edge. File-scope so detached nonisolated work
/// can use it without hopping to ShareViewModel's main actor.
private let shareImageMediaGate = DispatchSemaphore(value: 2)

/// Synchronous critical section; called from detached image work only.
private func withShareImageMediaSlot<T>(_ body: () -> T) -> T {
    shareImageMediaGate.wait()
    defer { shareImageMediaGate.signal() }
    return body()
}

/// Processes NSExtensionItems from the share sheet, saves files to the shared
/// container, and writes a PendingShare for the main app to consume.
///
/// Main-actor bound: the view controller reads its state when the time limit
/// cuts processing short, while a provider load may still be suspended.
///
/// [T-share-ext-io-off-main] Every byte-moving step below is deliberately
/// handed to a detached task. The class is `@MainActor`, so a plain
/// `FileManager.copyItem` / `UIImage(data:)` / `jpegData(compressionQuality:)`
/// inside it runs on the extension's MAIN thread — the same thread that has to
/// repaint the host app's share sheet. Sharing a handful of multi-megabyte
/// files (the reported case: several 2–6 MB .txt files from Filza, and photos)
/// then blocked that thread for the whole copy, so the share sheet froze before
/// Minis was ever asked to open. The extension has an 8 s processing budget
/// (`ShareViewController.processingLimit`), and `Data(contentsOf:)` on a large
/// image plus a JPEG re-encode can eat most of it on its own.
///
/// Only the bookkeeping (the candidate list) stays on the main actor.
@MainActor
final class ShareViewModel {
    private var pendingItems: [PendingShare.Item] = []
    private let inlineTextLimit = 1000
    /// [T-share-one-link] What the providers returned, before the rules in
    /// `ShareItemRules.reduce` decide what one share keeps.
    private var candidates: [ShareItemRules.Candidate] = []
    private var currentGroup = 0
    /// [R19.6 P6] Generation of one `processExtensionItems` run. Image work
    /// hops to a detached task; a result from an older run is never attached to
    /// the new run's candidate list.
    private var mediaPipelineGeneration: UInt64 = 0
    private static let maxSharedImageEdge: CGFloat = 2560

    /// How many items this share produced (after `processExtensionItems`).
    var itemCount: Int { pendingItems.count }

    /// Process all extension items from the share context.
    func processExtensionItems(_ extensionItems: [NSExtensionItem]) async {
        pendingItems.removeAll()
        candidates.removeAll()
        mediaPipelineGeneration &+= 1
        let generation = mediaPipelineGeneration

        // Create the transfer directory once, before any copy needs it.
        if let dir = SharedContainerStore.sharedFileDirectory {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        for (group, extensionItem) in extensionItems.enumerated() {
            guard let attachments = extensionItem.attachments else { continue }
            currentGroup = group

            for provider in attachments {
                guard !Task.isCancelled, generation == mediaPipelineGeneration else { return }
                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                    await processURL(provider)
                } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    await processText(provider)
                } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    await processImage(provider)
                } else if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                    await processVideo(provider)
                } else if provider.hasItemConformingToTypeIdentifier(UTType.item.identifier) {
                    await processFile(provider)
                }
            }
        }
        guard !Task.isCancelled, generation == mediaPipelineGeneration else { return }
        finalizeItems()
    }

    /// [T-share-one-link] Apply the rules, then turn what is left into items.
    /// Also called when processing is cut short by the extension's time limit,
    /// so whatever was loaded by then is still delivered.
    func finalizeItems() {
        // Late detached image results from this run (or an earlier one) must
        // not be appended after the candidate list is finalized.
        mediaPipelineGeneration &+= 1
        let kept = ShareItemRules.reduce(candidates)
        if kept.count != candidates.count {
            NSLog("[ShareExt] rules kept %d of %d loaded values", kept.count, candidates.count)
        }
        pendingItems = kept.compactMap { candidate in
            switch candidate.source {
            case .attachment:
                return .init(kind: .attachment, value: candidate.value)
            case .webURL:
                return .init(kind: .inlineText, value: candidate.value)
            case .text:
                guard candidate.value.count > inlineTextLimit else {
                    return .init(kind: .inlineText, value: candidate.value)
                }
                let fileName = "shared-text-\(UUID().uuidString.prefix(8)).txt"
                guard let dir = SharedContainerStore.sharedFileDirectory else { return nil }
                // Written synchronously on purpose: `save()` runs immediately
                // after this and the main app may read the file as soon as the
                // request completes, so a deferred write would race it. The
                // string is already in memory, so this is a disk write only —
                // the expensive work (image decode + JPEG re-encode) is what
                // the off-main helpers below exist for.
                try? candidate.value.write(to: dir.appendingPathComponent(fileName),
                                           atomically: true, encoding: .utf8)
                return .init(kind: .attachment, value: fileName)
            }
        }
    }

    private func add(_ source: ShareItemRules.Candidate.Source, _ value: String) {
        guard !Task.isCancelled else { return }
        candidates.append(.init(source: source, value: value, group: currentGroup))
    }

    /// Save pending share and return true on success.
    /// [T-share-buffer-merge] MERGE with any unconsumed previous share instead
    /// of overwriting it. Rapid consecutive shares (user shares screenshot A,
    /// then B a few seconds later, before the main app ran
    /// processPendingShare) used to silently lose A: this save() replaced the
    /// App Group record wholesale. Attachment file names are UUID-suffixed so
    /// the merged item lists never collide on disk. The 300s window matches
    /// checkForPendingShare's staleness cutoff; anything older is abandoned
    /// content whose files the main app will clean up.
    func save() -> Bool {
        guard !pendingItems.isEmpty else { return false }
        var items = pendingItems
        if let existing = SharedContainerStore.loadPendingShare(),
           Date().timeIntervalSince(existing.timestamp) < 300 {
            NSLog("[ShareExt] save: merging %d existing unconsumed items with %d new",
                  existing.items.count, pendingItems.count)
            // [T-share-one-link] The same link shared twice in a row stays one line.
            items = ShareItemRules.merge(existing: existing.items, new: items)
        }
        let share = PendingShare(items: items, timestamp: Date())
        SharedContainerStore.savePendingShare(share)
        return true
    }

    // MARK: - Processors

    private func processURL(_ provider: NSItemProvider) async {
        guard let item = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier),
              !Task.isCancelled, let url = item as? URL else { return }

        // file:// URLs are local files — treat as file attachment, not inline text
        if url.isFileURL {
            if let name = await Self.copyFileToShared(from: url) {
                add(.attachment, name)
            }
            return
        }

        add(.webURL, url.absoluteString)
    }

    private func processText(_ provider: NSItemProvider) async {
        guard let item = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier),
              let text = item as? String else { return }

        // Long text becomes a file in `finalizeItems`, after the rules ran.
        add(.text, text)
    }

    private func processImage(_ provider: NSItemProvider) async {
        let generation = mediaPipelineGeneration
        guard let item = try? await provider.loadItem(forTypeIdentifier: UTType.image.identifier),
              !Task.isCancelled, generation == mediaPipelineGeneration else { return }

        // Reduce the provider's payload to a value the detached task may carry
        // BEFORE leaving the main actor. Decoding and re-encoding a full-size
        // photo is the single most expensive thing this extension does, so none
        // of it may happen here on the main actor — `UIImage.jpegData` included.
        let payload: ImagePayload?
        if let image = item as? UIImage {
            payload = .image(ImageBox(image))
        } else if let data = item as? Data {
            payload = .encodedData(data)
        } else if let url = item as? URL {
            payload = .fileURL(url)
        } else {
            payload = nil
        }
        guard let payload else { return }

        let fileName: String? = await Task.detached(priority: .userInitiated) {
            let image: UIImage?
            switch payload {
            case .image(let box):
                image = box.image
            case .encodedData(let data):
                image = Self.downsample(imageData: data, maxPixelSize: Self.maxSharedImageEdge)
            case .fileURL(let url):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                image = Self.downsample(imageFileAt: url, maxPixelSize: Self.maxSharedImageEdge)
            }
            guard let image else { return nil }
            guard let jpeg = withShareImageMediaSlot({ autoreleasepool(invoking: { image.jpegData(compressionQuality: 0.85) }) }) else { return nil }
            return Self.writeJPEG(jpeg)
        }.value

        guard generation == mediaPipelineGeneration else { return }
        if let fileName { add(.attachment, fileName) }
    }

    /// [R19.6 P6] ImageIO sampled decode straight to the shared long-edge cap
    /// (never a full-resolution `UIImage(data:)` on a many-megapixel photo).
    nonisolated private static func downsample(imageData: Data, maxPixelSize: CGFloat) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(imageData as CFData, sourceOptions) else {
            return UIImage(data: imageData)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return UIImage(data: imageData)
        }
        return UIImage(cgImage: cgImage)
    }

    nonisolated private static func downsample(imageFileAt url: URL, maxPixelSize: CGFloat) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        if let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return UIImage(cgImage: cgImage)
            }
        }
        return (try? Data(contentsOf: url, options: .mappedIfSafe)).flatMap { UIImage(data: $0) }
    }

    /// What the provider handed us, narrowed to something a detached task may
    /// legally carry.
    private enum ImagePayload: Sendable {
        case image(ImageBox)
        case encodedData(Data)
        case fileURL(URL)
    }

    /// `UIImage` is immutable once decoded and only ever read here (a
    /// `jpegData` encode), so carrying it across the actor boundary is safe
    /// even though the type is not itself `Sendable`. It has to be carried,
    /// not encoded early: encoding it on the main actor is exactly the cost
    /// this fix removes.
    private struct ImageBox: @unchecked Sendable {
        let image: UIImage
        init(_ image: UIImage) { self.image = image }
    }

    /// Write already-encoded JPEG bytes into the shared container.
    ///
    /// `nonisolated` on purpose: it is called from the detached encode tasks
    /// above. It touches nothing on the main actor — only `FileManager` and the
    /// App Group container URL — and `SharedContainerStore` is not actor
    /// isolated, so no state can race.
    nonisolated private static func writeJPEG(_ data: Data) -> String? {
        guard let dir = SharedContainerStore.sharedFileDirectory else { return nil }
        let name = "shared-image-\(UUID().uuidString.prefix(8)).jpg"
        do {
            try data.write(to: dir.appendingPathComponent(name))
            return name
        } catch {
            NSLog("[ShareExt] image write failed: %@", error.localizedDescription)
            return nil
        }
    }

    private func processVideo(_ provider: NSItemProvider) async {
        guard let item = try? await provider.loadItem(forTypeIdentifier: UTType.movie.identifier),
              !Task.isCancelled, let url = item as? URL else { return }

        let ext = url.pathExtension.lowercased()
        let suffix = ext.isEmpty ? "mov" : ext
        let fileName = "shared-video-\(UUID().uuidString.prefix(8)).\(suffix)"
        if await Self.copy(from: url, toFileName: fileName) {
            add(.attachment, fileName)
        }
    }

    private func processFile(_ provider: NSItemProvider) async {
        guard let item = try? await provider.loadItem(forTypeIdentifier: UTType.item.identifier),
              !Task.isCancelled, let url = item as? URL else { return }

        let fileName = "shared-\(UUID().uuidString.prefix(8))_\(url.lastPathComponent)"
        if await Self.copy(from: url, toFileName: fileName) {
            add(.attachment, fileName)
        }
    }

    // MARK: - Off-main file work

    /// Copy a local file URL into the shared container, off the main thread.
    /// Images go through the JPEG pipeline so downstream sends stay small.
    private static func copyFileToShared(from url: URL) async -> String? {
        let ext = url.pathExtension.lowercased()
        let isImage = ["jpg", "jpeg", "png", "gif", "webp", "heic"].contains(ext)

        if isImage {
            let jpegName: String? = await Task.detached(priority: .userInitiated) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let image = Self.downsample(imageFileAt: url, maxPixelSize: Self.maxSharedImageEdge) else { return nil }
                guard let jpegData = withShareImageMediaSlot({ autoreleasepool(invoking: { image.jpegData(compressionQuality: 0.85) }) }) else { return nil }
                return Self.writeJPEG(jpegData)
            }.value
            // A file the image pipeline could not read is still a valid
            // attachment; fall through to the plain copy instead of dropping it.
            if let jpegName { return jpegName }
            guard !Task.isCancelled else { return nil }
        }

        let fileName = "shared-\(UUID().uuidString.prefix(8))_\(url.lastPathComponent)"
        return await copy(from: url, toFileName: fileName) ? fileName : nil
    }

    /// Plain byte copy into the shared container, off the main thread.
    private static func copy(from url: URL, toFileName fileName: String) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let dir = SharedContainerStore.sharedFileDirectory else { return false }
            do {
                try FileManager.default.copyItem(at: url, to: dir.appendingPathComponent(fileName))
                return true
            } catch {
                NSLog("[ShareExt] copy failed for %@: %@", url.lastPathComponent, error.localizedDescription)
                return false
            }
        }.value
    }
}
