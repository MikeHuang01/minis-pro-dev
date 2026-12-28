//
//  NativeMediaImageCache.swift
//  Minis - markdown renderer module (Views/Chat/Markdown)
//
//  Media plumbing shared by the renderer and the image / video attachments.
//
//  - nativeImageExts / nativeVideoExts / nativeAudioExts: decide whether a link
//    is rendered as an image, video or audio attachment (MarkdownNSRenderer).
//  - NativeMediaImageCache: decoded bitmaps plus a persisted record of each
//    image's pixel size, so ImageAttachment can reserve its final height before
//    the bitmap loads (no row jump when it arrives).
//  - displayTargetPixels / loadShared*: size + load media at display resolution
//    through ThumbnailCache's shared ImageIO / AVFoundation decode path.
//
//  [R19.4/R19.5 P6/E3] ThumbnailCache (Shared/) is the single decode owner for
//  every chat image/video/tile/preview/gallery path: request coalescing,
//  versioned/remote-revalidated entries and the `.network`/`.fileDecode` leases
//  all live there. NativeMediaImageCache is kept as the synchronous
//  fingerprint-keyed mirror (cell-recreation cache hits), the persisted
//  pixel-size record and the negative cache; it never starts a decode itself.
//
//  Module map and conventions: Bridge/SelectableMarkdownView.swift.
//

import AVFoundation
import Combine
import CoreText
import Photos
import SwiftUI
import UIKit

// MARK: - Media Extension Sets

let nativeImageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "tiff", "svg"]
let nativeVideoExts: Set<String> = ["mp4", "mov", "m4v", "avi", "mkv", "webm"]
let nativeAudioExts: Set<String> = ["mp3", "m4a", "wav", "aac", "ogg", "flac"]

// MARK: - Media Image Cache

final class NativeMediaImageCache {
    static let shared = NativeMediaImageCache()
    private let cache = NSCache<NSString, UIImage>()
    /// [R19.6 P6] Content-addressed decoded bitmaps for byte-backed images
    /// (data URIs, in-memory payloads, generated test images), sharing this
    /// class's role as the app's unified image cache. Decodes are coalesced and
    /// run under `ThumbnailCache`'s `.fileDecode` lease with cancellation and a
    /// generation guard (memory warning / background / invalidate).
    private let decodedCache = NSCache<NSString, UIImage>()
    private let decodedCoordinator = ThumbnailRequestCoordinator<UIImage>()
    /// Persistent record of image pixel sizes, keyed by canonical source URL.
    /// Used by `ImageAttachment.attachmentBounds` to compute the correct
    /// attachment height *before* the bitmap is loaded, so the cell self-sizes
    /// to the final layout on the very first pass — instead of locking at the
    /// 200pt placeholder, then losing the trailing markdown text below the
    /// image to clipsToBounds when the late `invalidateCellSizeIfNeeded` grow
    /// is rejected by SwiftUI's UIHostingConfiguration cache.
    ///
    /// Backed by UserDefaults so cold starts (the symptom case: app killed →
    /// re-entered conversation, or message-list session re-load from disk)
    /// already have the size on the very first attachmentBounds call.
    /// [AttachHang preload-bounds]
    private static let defaultsKey = "MinisImageSizes_v1"
    private var sizes: [String: CGSize]
    private let sizesLock = NSLock()
    private init() {
        cache.countLimit = 50
        decodedCache.countLimit = 64
        // These mirrors outlive evictions from ThumbnailCache. A count alone
        // admits dozens of 2048² bitmaps (~16 MiB each). Keep small-image
        // reuse but charge the actual decoded row stride, not compressed bytes.
        cache.totalCostLimit = 24 * 1024 * 1024
        decodedCache.totalCostLimit = 24 * 1024 * 1024
        // Hydrate from UserDefaults. Stored as ["src": "wxh"] (string-encoded
        // so the dictionary serialises cleanly through plist encoding).
        var loaded: [String: CGSize] = [:]
        if let raw = UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: String] {
            for (k, v) in raw {
                let parts = v.split(separator: "x")
                if parts.count == 2,
                   let w = Double(parts[0]),
                   let h = Double(parts[1]) {
                    loaded[k] = CGSize(width: w, height: h)
                }
            }
        }
        self.sizes = loaded

        // A full clear (memory warning / background) or a cache invalidation
        // must also drop byte-backed entries and stop in-flight decodes from
        // refilling them.
        NotificationCenter.default.addObserver(
            forName: ThumbnailCache.didChangeNotification, object: nil, queue: nil
        ) { [weak self] note in
            let all = ((note.userInfo ?? [:])[ThumbnailCache.changedAllKey] as? Bool) ?? false
            guard all else { return }
            self?.invalidateSharedDecodedImages()
        }
        // Byte-backed loads can run before ThumbnailCache.shared is created.
        for name in [UIApplication.didReceiveMemoryWarningNotification, UIApplication.didEnterBackgroundNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.invalidateSharedDecodedImages()
            }
        }
    }

    func image(for key: String) -> UIImage? { cache.object(forKey: key as NSString) }
    func set(_ image: UIImage, for key: String) {
        let cost = ThumbnailCache.cost(of: image)
        guard cost <= cache.totalCostLimit else { cache.removeObject(forKey: key as NSString); return }
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    // MARK: - [R19.6 P6] Shared byte-backed decode cache

    /// A cancellable waiter on a shared byte-backed decode.
    final class DataDecodeRequest {
        fileprivate let key: String
        fileprivate let ticket: ThumbnailRequestCoordinator<UIImage>.Ticket
        private weak var owner: NativeMediaImageCache?
        private let lock = NSLock()
        private var finished = false

        fileprivate init(key: String, ticket: ThumbnailRequestCoordinator<UIImage>.Ticket,
                         owner: NativeMediaImageCache) {
            self.key = key
            self.ticket = ticket
            self.owner = owner
        }

        /// Stop waiting; the decode is shared and keeps running for other waiters.
        func cancel() {
            lock.lock()
            if finished { lock.unlock(); return }
            finished = true
            lock.unlock()
            owner?.cancelSharedDecode(ticket: ticket, key: key)
        }

        fileprivate func markFinished() { lock.lock(); finished = true; lock.unlock() }
        var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }
    }

    func cachedSharedDecodedImage(for key: String) -> UIImage? {
        decodedCache.object(forKey: key as NSString)
    }

    func storeSharedDecodedImage(_ image: UIImage, for key: String) {
        let cost = ThumbnailCache.cost(of: image)
        guard cost <= decodedCache.totalCostLimit else { decodedCache.removeObject(forKey: key as NSString); return }
        decodedCache.setObject(image, forKey: key as NSString, cost: cost)
    }

    /// Release both bitmap mirrors, keeping size hints for stable layout.
    func invalidateSharedDecodedImages() {
        _ = decodedCoordinator.invalidate()
        cache.removeAllObjects()
        decodedCache.removeAllObjects()
    }

    fileprivate func cancelSharedDecode(ticket: ThumbnailRequestCoordinator<UIImage>.Ticket, key: String) {
        decodedCoordinator.cancel(ticket: ticket, key: key)
    }

    /// Load a decoded bitmap for in-memory bytes through the shared bounded
    /// decode path: one decode per fingerprint + max pixel size, every waiter
    /// called once, `.fileDecode` lease, cancellable, invalidation-safe.
    @discardableResult
    func loadSharedDecodedImage(
        forData data: Data,
        fingerprint: String,
        maxPixelSize: CGFloat,
        completion: @escaping (UIImage?) -> Void
    ) -> DataDecodeRequest {
        let key = "data:\(Int(maxPixelSize)):\(fingerprint)"
        if let cached = decodedCache.object(forKey: key as NSString) {
            let request = DataDecodeRequest(
                key: key, ticket: ThumbnailRequestCoordinator<UIImage>.completedTicket(), owner: self)
            request.markFinished()
            completion(cached)
            return request
        }
        // Install the waiter in the same critical section as joining. A fast
        // leader used to finish between join() and addWaiter(), losing a wakeup.
        let joined = decodedCoordinator.join(key, makeRequest: {
            DataDecodeRequest(key: key, ticket: $0, owner: self)
        }) { request, image in
            request.markFinished()
            completion(image)
        }
        let request = joined.request
        guard joined.isLeader else { return request }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let done = DispatchSemaphore(value: 0)
            Task.detached(priority: .userInitiated) {
                defer { done.signal() }
                _ = try? await HeavyResourceScheduler.shared.withLease(.fileDecode) {
                    let decoded = Self.downsampleForSharedDecode(data: data, maxPixelSize: maxPixelSize)
                    self.finishSharedDecode(key: key, image: decoded)
                }
            }
            done.wait()
        }
        return request
    }

    /// Synchronous compatibility API for legacy non-async model conversion.
    /// New callers should use `loadSharedDecodedImage`; this adapter still
    /// performs the decode on the shared worker under `.fileDecode`, with the
    /// same coalescing, cancellation generation and bounded cache.
    func loadSharedDecodedImageSync(
        forData data: Data, fingerprint: String, maxPixelSize: CGFloat
    ) -> UIImage? {
        let key = "data:\(Int(maxPixelSize)):\(fingerprint)"
        if let cached = cachedSharedDecodedImage(for: key) { return cached }
        let semaphore = DispatchSemaphore(value: 0)
        let resultLock = NSLock()
        var result: UIImage?
        _ = loadSharedDecodedImage(forData: data, fingerprint: fingerprint, maxPixelSize: maxPixelSize) { image in
            resultLock.lock()
            result = image
            resultLock.unlock()
            semaphore.signal()
        }
        semaphore.wait()
        resultLock.lock()
        defer { resultLock.unlock() }
        return result
    }

    /// Decode already-coalesced bytes under the lease: callers hold `.fileDecode`.
    private static func downsampleForSharedDecode(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return UIImage(cgImage: cgImage)
        }
        return UIImage(data: data)
    }

    private func finishSharedDecode(key: String, image: UIImage?) {
        decodedCoordinator.finish(key, payload: image) { [weak self] payload in
            self?.storeSharedDecodedImage(payload, for: key)
        }
    }

    // MARK: - [T-ios-failed-image-refetch-storm] Negative (failure) cache
    //
    // A broken HTTP(S) image URL has no per-instance retry budget across cell
    // reuse: scrolling recycles the cell, CACHE-WIPE recreates the
    // ImageAttachment with retriesRemaining reset, so the SAME failing URL
    // re-fetches on every recycle. Each failed fetch fires onLoad → updateAttachment
    // Views → re-render → re-fetch, a main-thread storm that shows up as the
    // residual scroll-deceleration jank on image-heavy sessions (device log:
    // 28 MinisImage + 19 AttachHotPath events on a single 115ms landing frame,
    // all the same FAILED url). Record failures process-wide with a short TTL
    // so a recycled cell doesn't re-hit the network; the TTL lets a transient
    // network error recover later (a fresh attempt after the window).
    private var failedSources: [String: CFAbsoluteTime] = [:]
    private let failedLock = NSLock()
    /// How long a failed source stays suppressed before a retry is allowed.
    private let failureTTL: CFAbsoluteTime = 60

    /// True if `src` failed to load within the last `failureTTL` seconds.
    func isRecentlyFailed(_ src: String) -> Bool {
        failedLock.lock(); defer { failedLock.unlock() }
        guard let t = failedSources[src] else { return false }
        if CFAbsoluteTimeGetCurrent() - t > failureTTL {
            failedSources.removeValue(forKey: src)  // expired — allow a fresh attempt
            return false
        }
        return true
    }

    /// Record that `src` failed to produce an image (negative-cache it).
    func recordFailure(_ src: String) {
        failedLock.lock(); failedSources[src] = CFAbsoluteTimeGetCurrent(); failedLock.unlock()
    }

    /// Clear a source's failure record (call on a successful load so a URL that
    /// recovered isn't suppressed by a stale entry).
    func clearFailure(_ src: String) {
        failedLock.lock(); failedSources.removeValue(forKey: src); failedLock.unlock()
    }

    /// Lookup the recorded pixel size for a source URL (canonical form, no
    /// fingerprint suffix). Returns nil if we've never loaded this URL.
    func size(forSource src: String) -> CGSize? {
        sizesLock.lock(); defer { sizesLock.unlock() }
        return sizes[src]
    }
    /// Record a source URL → pixel-size mapping. Call once after a successful
    /// image decode. Persists to UserDefaults so cold starts can use it.
    func recordSize(_ size: CGSize, forSource src: String) {
        sizesLock.lock()
        if sizes[src] == size {
            sizesLock.unlock()
            return
        }
        sizes[src] = size
        let snapshot = sizes
        sizesLock.unlock()
        // Encode and persist outside the lock (UserDefaults can be slow).
        let encoded: [String: String] = snapshot.mapValues { "\($0.width)x\($0.height)" }
        UserDefaults.standard.set(encoded, forKey: Self.defaultsKey)
    }
}

/// [T-ios-image-single-writer] The `maxPixelSize` for decoding a chat-transcript
/// image at DISPLAY size, computed from the header dimensions in `data`.
///
/// Chat images render at ≤ `ImageAttachment.maxImageWidth` points wide, so the
/// sharpest bitmap the screen can ever show is `maxWidth × screenScale` pixels
/// wide. Decoding straight to that target replaces the old two-stage pipeline
/// (decode at a generic 2048 cap, then re-decode from disk at ~2× display width
/// from inside `attachmentBounds`) whose second stage was both a memory
/// double-spend and the placeholder-stuck race described at that call site.
///
/// `CGImageSourceThumbnailMaxPixelSize` caps the LONGEST side, so a tall
/// portrait image capped naively at the width target would come out soft: for
/// aspect > 1 the cap is scaled up so the WIDTH still lands on the target,
/// bounded by the old 2048 ceiling so a pathological strip image cannot blow
/// the decode budget. Wide images cap at the width target directly — strictly
/// less memory than the old 2048 first stage, and at 3× scale strictly sharper
/// than the old second stage (which targeted 2× display width).
///
/// `screenScale` is passed in (not read from UIScreen here) so callers off the
/// main thread stay warning-free; capture it before detaching.
///
/// [R19.4 P6/E3] URL-based header calculation: reads ONLY the ImageIO header
/// from the URL, never pixel data.
///
/// The real chat image path now hands the file to `ThumbnailCache` instead of
/// reading its bytes into `Data` first. Reading ONLY the ImageIO header from
/// the URL keeps the exact same display-resolution cap (and EXIF handling) as
/// the old Data-based calculation, without a full read or decode on the caller.
func displayTargetPixels(forFileAt url: URL, screenScale: CGFloat) -> CGFloat {
    ThumbnailSizing.displayMaxPixelSize(forFileAt: url, screenScale: screenScale)
}

// MARK: - Shared media loaders [R19.5 P6/E3]

/// True for remote HTTP(S) media URLs (everything else is treated as local).
func isRemoteMediaURL(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased() else { return false }
    return scheme == "http" || scheme == "https"
}

/// [R19.5] Load a thumbnail for any local or remote media URL through
/// `ThumbnailCache.shared`: local files are version-fingerprinted off-main;
/// remote URLs are downloaded/revalidated and decoded under the scheduler's
/// `.network` / `.fileDecode` leases. This is the single entry point used by
/// the previews, galleries, tiles and chat input chips.
@MainActor
func loadSharedThumbnail(for url: URL, maxSize: CGFloat = 400) async -> UIImage? {
    if isRemoteMediaURL(url) {
        return await ThumbnailCache.shared.remoteThumbnail(for: url, sizing: .maxPixel(maxSize))
    }
    let path = url.path
    let fingerprint = await Task.detached(priority: .utility) {
        mediaFileVersionFingerprint(at: path)
    }.value
    guard !Task.isCancelled else { return nil }
    return await ThumbnailCache.shared.thumbnail(for: path, fingerprint: fingerprint, maxSize: maxSize)
}

/// [R19.5] Full-screen preview: keep the original resolution while still
/// coalescing concurrent loads and holding the `.fileDecode` lease for the
/// actual decode.
@MainActor
func loadSharedFullImage(for url: URL) async -> UIImage? {
    if isRemoteMediaURL(url) {
        return await ThumbnailCache.shared.remoteThumbnail(for: url, sizing: .original)
    }
    let path = url.path
    let prepared = await Task.detached(priority: .utility) { () -> (String, CGFloat)? in
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let fullSize = ThumbnailSizing.maxPixelSize(forFileAt: url) ?? 2048
        return (mediaFileVersionFingerprint(at: path), fullSize)
    }.value
    guard !Task.isCancelled, let (fingerprint, maxSize) = prepared else { return nil }
    return await ThumbnailCache.shared.thumbnail(for: path, fingerprint: fingerprint, maxSize: maxSize)
}

/// [R19.5] Resolve a `minis://`, `file://` or `http(s)://` media source
/// off-main and load it through the shared cache (galleries and messages).
@MainActor
func loadSharedImage(source: String, maxSize: CGFloat = 2048) async -> UIImage? {
    guard let url = URL(string: source) else { return nil }
    if url.scheme == "minis" {
        let resolved = await Task.detached(priority: .utility) {
            resolveMinisFileURLCached(url: url)
        }.value
        guard let fileURL = resolved, !Task.isCancelled else { return nil }
        return await loadSharedThumbnail(for: fileURL, maxSize: maxSize)
    }
    return await loadSharedThumbnail(for: url, maxSize: maxSize)
}

// MARK: - [R19.6 P6] Cache-only placeholder lookup + observable invalidation

/// [R19.6 P6] Synchronous, cache-only lookup used to put an already-decoded
/// bitmap on screen while the full-resolution load runs (ToolLiveSheet full
/// screen, quick previews). Never stats, never decodes, never hits the network
/// — safe to call from a SwiftUI `body` / `onAppear`.
func cachedSharedThumbnail(for url: URL, maxSize: CGFloat? = nil) -> UIImage? {
    if isRemoteMediaURL(url) {
        return ThumbnailCache.shared.cachedRemoteThumbnail(for: url, sizing: .maxPixel(maxSize ?? 400))
    }
    return ThumbnailCache.shared.anyCachedThumbnail(forPath: url.path, maxSize: maxSize)
}

/// [R19.6 P6] Deterministic content fingerprint for byte-backed images (data
/// URIs, in-memory payloads, generated test images). FNV-1a 64 over the bytes
/// plus their length: the same bytes always get the same shared-cache key,
/// independent of process lifetime (unlike `Data.hashValue`).
func mediaContentFingerprint(_ data: Data) -> String {
    var hash: UInt64 = 0xcbf29ce484222325
    for byte in data {
        hash ^= UInt64(byte)
        hash = hash &* 0x100000001b3
    }
    return "\(data.count)-\(String(hash, radix: 16))"
}

/// [R19.6 P6] Observable bridge for `ThumbnailCache.didChangeNotification`.
///
/// A view that keeps a decoded bitmap in `@State` (Soul icon, gallery,
/// full-screen tool image, ...) owns one of these and folds `generation` into
/// its async load id. Every cache invalidation / supersede / foreground event
/// bumps `generation` on the main actor, the view re-renders, its load task
/// re-runs, and the new bitmap replaces the stale one — no "next render"
/// dependency. `pathFilter` narrows the relay to one local path or remote URL
/// string; nil listens to every change.
final class MediaCacheInvalidationRelay: ObservableObject {
    @Published private(set) var generation: UInt64 = 0
    private var observer: NSObjectProtocol?

    init(pathFilter: String? = nil) {
        observer = NotificationCenter.default.addObserver(
            forName: ThumbnailCache.didChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let info = note.userInfo ?? [:]
            let all = (info[ThumbnailCache.changedAllKey] as? Bool) ?? false
            var matches = all || info[ThumbnailCache.changedAllKey] != nil
            if !matches, let filter = pathFilter {
                let single = info[ThumbnailCache.changedPathKey] as? String
                let many = info[ThumbnailCache.changedPathsKey] as? [String] ?? []
                matches = single == filter || many.contains(filter)
            } else if pathFilter == nil {
                // Foreground (empty paths, all == false) still matters to
                // remote views; any invalidation matters to unfiltered relays.
                matches = true
            }
            guard matches else { return }
            guard let self else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.generation &+= 1
            }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}

/// [R19.6 P6] Shared, content-addressed decode of byte-backed images (data
/// URIs, in-memory payloads, generated test images) through `ThumbnailCache`'s
/// bounded decode queue and `.fileDecode` lease, coalesced per fingerprint.
/// `synchronousFallback` is only reached on legacy synchronous call sites and
/// is bounded to `maxPixelSize` so a malformed payload cannot force a
/// full-resolution decode on the caller.
@MainActor
func loadSharedDecodedImage(data: Data, fingerprint: String, maxPixelSize: CGFloat) async -> UIImage? {
    let key = "data:\(Int(maxPixelSize)):\(fingerprint)"
    if let cached = NativeMediaImageCache.shared.cachedSharedDecodedImage(for: key) {
        return cached
    }
    let box = SharedDecodeBox()
    return await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<UIImage?, Never>) in
            box.arm(continuation)
            if box.isCancelled { box.resume(nil); return }
            let request = NativeMediaImageCache.shared.loadSharedDecodedImage(
                forData: data, fingerprint: fingerprint, maxPixelSize: maxPixelSize
            ) { image in
                box.resume(image)
            }
            box.attach(request)
            if box.isCancelled { request.cancel(); box.resume(nil) }
        }
    } onCancel: {
        box.cancel()
    }
}

/// [R19.6 P6] Cache-only shared lookup for an already-decoded byte-backed
/// image. Safe from `body`.
func cachedSharedDecodedImage(data: Data, fingerprint: String, maxPixelSize: CGFloat) -> UIImage? {
    NativeMediaImageCache.shared.cachedSharedDecodedImage(for: "data:\(Int(maxPixelSize)):\(fingerprint)")
}

private final class SharedDecodeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UIImage?, Never>?
    private var request: NativeMediaImageCache.DataDecodeRequest?
    private var resumed = false
    private var cancelled = false

    func arm(_ continuation: CheckedContinuation<UIImage?, Never>) {
        lock.lock(); self.continuation = continuation; lock.unlock()
    }
    func attach(_ request: NativeMediaImageCache.DataDecodeRequest) {
        lock.lock(); self.request = request; let c = cancelled; lock.unlock()
        if c { request.cancel() }
    }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() {
        lock.lock()
        cancelled = true
        let pending = continuation
        let alreadyResumed = resumed
        // Cancellation can run before arm(). In that case leave the delivery
        // open: the post-arm cancellation check must still resume it with nil.
        if pending != nil && !alreadyResumed { resumed = true; continuation = nil }
        let req = request
        lock.unlock()
        req?.cancel()
        if !alreadyResumed { pending?.resume(returning: nil) }
    }
    func resume(_ image: UIImage?) {
        lock.lock()
        guard !resumed else { lock.unlock(); return }
        resumed = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: image)
    }
}
