import AVFoundation
import Foundation
import ImageIO
import UIKit

/// [R19.5] Shared image sizing helpers used by `ThumbnailCache`, the chat media
/// helpers (`NativeMediaImageCache`) and the full-screen previews.
///
/// Kept in Shared so the decode cache and the view layer cannot drift on the
/// display-resolution rule: chat images render at <= 400 pt wide, so the sharp
/// target is 400 pt x screen scale in pixels, with portrait images scaling the
/// longest-edge cap up so the WIDTH still reaches the target (bounded at 2048).
enum ThumbnailSizing {
    /// Longest-edge cap for a chat transcript image. Falls back to the
    /// historical generic 2048 cap when the ImageIO header cannot be read.
    static func displayMaxPixelSize(
        for data: Data, screenScale: CGFloat, maxWidth: CGFloat = 400, hardCap: CGFloat = 2048
    ) -> CGFloat {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithData(data as CFData, opts),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, opts) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else { return hardCap }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value
        return displayTargetPixels(pixelWidth: w, pixelHeight: h, orientation: orientation,
                                   screenScale: screenScale, maxWidth: maxWidth, hardCap: hardCap)
    }

    /// URL-based counterpart: reads only the ImageIO header, never pixel data.
    static func displayMaxPixelSize(
        forFileAt url: URL, screenScale: CGFloat, maxWidth: CGFloat = 400, hardCap: CGFloat = 2048
    ) -> CGFloat {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, opts) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else { return hardCap }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value
        return displayTargetPixels(pixelWidth: w, pixelHeight: h, orientation: orientation,
                                   screenScale: screenScale, maxWidth: maxWidth, hardCap: hardCap)
    }

    /// Native displayed longest edge (pixels) of an image, from its header only.
    /// Used by full-screen previews so they keep decoding the original
    /// resolution while still going through ThumbnailCache's coalescing/lease.
    static func maxPixelSize(for data: Data) -> CGFloat? {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithData(data as CFData, opts),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, opts) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else { return nil }
        return CGFloat(max(w, h))
    }

    static func maxPixelSize(forFileAt url: URL) -> CGFloat? {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, opts) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else { return nil }
        return CGFloat(max(w, h))
    }

    private static func displayTargetPixels(
        pixelWidth w: Double, pixelHeight h: Double, orientation: UInt32?,
        screenScale: CGFloat, maxWidth: CGFloat, hardCap: CGFloat
    ) -> CGFloat {
        let widthTargetPx = maxWidth * max(screenScale, 1)
        var dispW = w, dispH = h
        if let o = orientation, (5...8).contains(o) {
            swap(&dispW, &dispH)
        }
        let aspect = dispH / dispW
        let longestForSharpWidth = aspect > 1 ? widthTargetPx * aspect : widthTargetPx
        return min(longestForSharpWidth, hardCap)
    }
}

/// [R19.5] How a remote image should be decoded once its bytes arrive.
enum RemoteImageSizing: Sendable {
    /// Longest-edge cap in pixels (thumbnails, galleries, fixed targets).
    case maxPixel(CGFloat)
    /// Chat-transcript display sizing: same rule as `displayTargetPixels(for:screenScale:)`.
    case display(scale: CGFloat, width: CGFloat = 400)
    /// Full-screen preview: decode at the original's native longest edge.
    case original

    fileprivate var token: String {
        switch self {
        case .maxPixel(let pixels): return "p\(Int(pixels))"
        case .display(let scale, let width): return "d\(Int(width))@\(Int((scale * 100).rounded()))"
        case .original: return "full"
        }
    }

    fileprivate func targetPixelSize(for data: Data) -> CGFloat {
        switch self {
        case .maxPixel(let pixels): return pixels
        case .display(let scale, let width):
            return ThumbnailSizing.displayMaxPixelSize(for: data, screenScale: scale, maxWidth: width)
        case .original:
            return ThumbnailSizing.maxPixelSize(for: data) ?? 2048
        }
    }

    /// [R19.6 P6] Target for a remote video poster. The bytes are not in hand
    /// (AVFoundation pulls only the moov/frame ranges it needs), so `.display`
    /// uses the sharp-width target directly instead of measuring a header.
    fileprivate var videoTargetPixelSize: CGFloat {
        switch self {
        case .maxPixel(let pixels): return pixels
        case .display(let scale, let width): return min(max(width * max(scale, 1), 400), 2048)
        case .original: return 2048
        }
    }
}

/// Thread-safe thumbnail cache with async loading and downsampling.
/// [R19.4 P6/E3] The real chat media paths — ImageAttachment, VideoAttachment
/// and the attachment image/video/preview tiles in MinisMediaViews — load
/// through it (with a caller-observed version fingerprint), so this is where
/// their decode coalescing, overwrite invalidation and `.fileDecode` lease live.
///
/// [T-thumbnail-request-coordination] P6 rewrote the request path. What was
/// wrong with the old one, and what replaced it:
///
///  1. A second caller for a key already being decoded slept a FIXED 100 ms,
///     then looked in the cache ONCE and returned nil if the decode was slower
///     than that. A 300 ms image was therefore permanent `nil` for every caller
///     after the first, which is the "slow image never appears" symptom. Now
///     waiters JOIN the decode via `ThumbnailRequestCoordinator`: one decode,
///     every waiter called exactly once with the real result, each cancellable.
///  2. Keys were `path + maxSize` only, so a file rewritten in place kept
///     showing its old thumbnail until the count limit swept it. Entries now
///     carry a `FileVersion` (size, mtime in s+ns, inode, plus an app-side write
///     generation), and a lookup whose version no longer matches is a miss.
///     The stat that produces it happens on the loader thread — never in a
///     SwiftUI `body`.
///  3. A decode in flight across a memory warning / background kept writing its
///     result into the cache that had just been cleared. `removeAll()` now bumps
///     the coordinator's generation, and a result whose generation is stale is
///     delivered to its waiters but NOT stored.
///  4. Cost was `width x height x 4`, which is the wrong number whenever the
///     bitmap is padded: it is now the real `bytesPerRow * height` of the
///     decoded CGImage.
///  5. Decodes were unbounded. At most `Limits.maxConcurrentLoads` run at once;
///     a file above `maxFallbackBytes` never takes the whole-file fallback, so a
///     400 MB file cannot be read into memory to make a 64 pt tile.
///
/// What is unchanged: the public API (`shared`, `cachedThumbnail`, `loadThumbnail`,
/// `thumbnail(for:) async`, `removeAll`), the 100-item / 50 MiB budget, and the
/// ImageIO downsample path — which is also what makes PDF first-page thumbnails
/// work. Video posters keep working through the AVFoundation branch below.
/// Opening the ORIGINAL is already the product's behaviour (`ImagePreviewView`,
/// `MinisImageFilePreviewView`, `MinisVideoFullscreenPlayer`); `originalFileURL`
/// is here so a tile can hand the untouched file to that existing UI instead of
/// re-decoding the thumbnail.
final class ThumbnailCache {
    static let shared = ThumbnailCache()

    /// [R19.6 P6] Observable invalidation. Posted on the main queue whenever a
    /// cached bitmap is dropped or superseded (`noteFileRewritten`,
    /// `noteRemoteResourceChanged`, a remote 200, a foreground epoch bump, or
    /// `removeAll`). Views that keep a decoded bitmap in `@State` listen here
    /// and reload, so an already-displayed static view no longer waits for the
    /// next render to show the new file/version.
    static let didChangeNotification = Notification.Name("MinisThumbnailCacheDidChange")
    /// `userInfo`: one changed path/URL (`changedPathKey`), several
    /// (`changedPathsKey`), or `changedAllKey == true` for a full clear/foreground.
    static let changedPathKey = "path"
    static let changedPathsKey = "paths"
    static let changedAllKey = "all"

    /// The knobs. One place, so they can be argued about.
    struct Limits {
        /// Entries kept before the LRU sweep.
        var countLimit: Int
        /// Estimated bytes kept before the LRU sweep.
        var costLimit: Int
        /// Decodes running at once, across the whole app.
        var maxConcurrentLoads: Int
        /// Above this, no whole-file fallback: ImageIO's incremental reader or
        /// nothing.
        var maxFallbackBytes: Int

        static let shipping = Limits(
            countLimit: 100,
            costLimit: 50 * 1024 * 1024,
            maxConcurrentLoads: 4,
            maxFallbackBytes: 32 * 1024 * 1024)

        static let `default` = Limits.shipping
    }

    /// One cached bitmap plus what it is and what it costs.
    private struct Entry {
        let image: UIImage
        /// `bytesPerRow * height` of the decoded CGImage.
        let cost: Int
        let version: FileVersion
        /// When a remote entry was last confirmed fresh (0 for local files).
        /// Remote entries are revalidated after `remoteFreshnessInterval`.
        let fetchedAt: CFAbsoluteTime
        /// [R19.6 P6] Foreground epoch this remote bitmap was last confirmed
        /// in. A newer foreground epoch makes the next appearance revalidate
        /// with a conditional GET (the cached bitmap is still shown at once).
        let validatedEpoch: UInt64
    }

    private struct RemoteValidators {
        let etag: String?
        let lastModified: String?
    }

    private struct RemoteFetchResult {
        let image: UIImage?
        let validators: RemoteValidators?
        let notModified: Bool
    }

    /// Freshness window for remotely fetched images (seconds). After it, the
    /// next load for the same URL does a conditional HTTP request: a 304 keeps
    /// the cached bitmap, a 200 decodes and stores the new bytes (same-URL
    /// updates cannot stay stale forever). `minisMediaCacheKey` folds a bucket
    /// of this window into HTTP keys so SwiftUI tasks revisit the image.
    static let remoteFreshnessInterval: CFAbsoluteTime = 60

    /// [R19.6 P6] Appearance-driven conditional revalidation is event-driven:
    /// every `loadRemoteThumbnail` hit on a cached bitmap starts ONE coalesced
    /// background conditional GET, throttled to at most one attempt per URL +
    /// sizing per this interval (foreground returns always revalidate). This
    /// is an appearance hint, NOT a push notification.
    static let remoteRevalidationMinInterval: CFAbsoluteTime = 2

    /// Identity of the file on disk. `writeGeneration` covers the case the
    /// filesystem cannot: the app itself replacing a file whose mtime has not
    /// moved yet (same-second rewrite on a coarse filesystem, or a write that
    /// is still in flight).
    struct FileVersion: Equatable {
        let size: Int64
        let modSeconds: Int64
        let modNanoseconds: Int64
        let inode: UInt64
        let writeGeneration: UInt64

        /// Nothing on disk, or the stat failed: a version that never equals a
        /// real one, so a stale entry can never validate against it.
        static let unknown = FileVersion(
            size: -1, modSeconds: -1, modNanoseconds: -1, inode: 0, writeGeneration: 0)

        var isKnown: Bool { size >= 0 }
    }

    /// A load the caller can abandon. Returned by `loadThumbnail`; also what the
    /// async wrapper uses to unregister on task cancellation.
    final class ThumbnailRequest {
        fileprivate let key: String
        fileprivate let ticket: ThumbnailRequestCoordinator<UIImage>.Ticket
        private weak var cache: ThumbnailCache?
        private let lock = NSLock()
        private var finished = false

        fileprivate init(key: String,
                         ticket: ThumbnailRequestCoordinator<UIImage>.Ticket,
                         cache: ThumbnailCache) {
            self.key = key
            self.ticket = ticket
            self.cache = cache
        }

        /// Stop waiting. The decode itself is shared, so it is NOT cancelled
        /// while another waiter still wants it; this caller is simply never
        /// called back.
        func cancel() {
            lock.lock()
            if finished { lock.unlock(); return }
            finished = true
            lock.unlock()
            cache?.cancel(ticket: ticket, key: key)
        }

        fileprivate func markFinished() {
            lock.lock(); finished = true; lock.unlock()
        }

        var isFinished: Bool {
            lock.lock(); defer { lock.unlock() }
            return finished
        }
    }

    private let limits: Limits

    // MARK: State (all under `lock`)

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    /// Least-recently-used → most-recently-used.
    private var lru: [String] = []
    private var totalCost = 0
    /// Last version each path was seen at, learned on the loader thread. This
    /// is what makes a main-thread lookup able to answer "is my entry stale?"
    /// WITHOUT a stat.
    private var knownVersions: [String: FileVersion] = [:]
    /// App-side write counter per path, folded into `FileVersion`.
    private var writeGenerations: [String: UInt64] = [:]
    /// App-side invalidation counter for remote URLs, folded into their
    /// synthetic `FileVersion`.
    private var remoteGenerations: [String: UInt64] = [:]
    /// HTTP validators (ETag / Last-Modified) from the last successful fetch
    /// of each remote URL. Keyed by `url.absoluteString`, under `lock`.
    private var remoteValidators: [String: RemoteValidators] = [:]
    /// [R19.6 P6] Bumped when the app returns to the foreground; remote entries
    /// validated in an older epoch revalidate on their next appearance.
    private var foregroundEpoch: UInt64 = 0
    /// [R19.6 P6] Monotonic observable invalidation counter (mirrored into the
    /// change notification so a pull-based observer can detect missed posts).
    private var changeEpoch: UInt64 = 0
    /// Last time a background conditional revalidation was launched per key.
    private var remoteLastValidationAttempt: [String: CFAbsoluteTime] = [:]
    /// App-side invalidation counter for byte-backed (data URI / in-memory)
    /// entries, the data analogue of `writeGenerations`.
    private var dataGenerations: [String: UInt64] = [:]

    private let coordinator = ThumbnailRequestCoordinator<UIImage>()

    /// Bounded decode width. `OperationQueue` rather than a semaphore so a
    /// queued decode can be cancelled when nobody is waiting any more.
    private let loadQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "ThumbnailCache.load"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = Limits.shipping.maxConcurrentLoads
        return queue
    }()

    private init() {
        self.limits = Limits.shipping
        loadQueue.maxConcurrentOperationCount = limits.maxConcurrentLoads

        // A memory warning and backgrounding both mean "free this now". Both
        // also invalidate in-flight decodes, so a decode that finishes after
        // this point cannot refill the cache it just left.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: nil
        ) { [weak self] _ in
            self?.removeAll()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: nil
        ) { [weak self] _ in
            self?.removeAll()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: nil
        ) { [weak self] _ in
            self?.handleForeground()
        }
    }

    /// Test seam: the shipping cache is a singleton, but the behaviour below is
    /// worth exercising with its own limits.
    init(limits: Limits) {
        self.limits = limits
        loadQueue.maxConcurrentOperationCount = limits.maxConcurrentLoads
    }

    // MARK: - Sync (cache-only)

    /// Returns the cached thumbnail if available, nil otherwise.
    ///
    /// Cheap by construction: no `stat`, no decode, safe from `body`. An entry
    /// whose file has been rewritten since it was stored (as far as the last
    /// off-main observation knows) counts as a miss and is dropped.
    func cachedThumbnail(for path: String, maxSize: CGFloat = 400) -> UIImage? {
        cachedThumbnail(for: path, fingerprint: nil, maxSize: maxSize)
    }

    /// [R19.4 P6/E3] Version-aware cache-only lookup.
    ///
    /// `fingerprint` is the caller's observed version of the file (size +
    /// mtime, optionally the app-side write generation). It is part of the
    /// cache key, so a same-path rewrite with a new fingerprint is a miss even
    /// before this cache has re-statted the file itself. `nil` keeps the
    /// original path + maxSize key (and behaviour) for existing callers.
    func cachedThumbnail(for path: String, fingerprint: String?, maxSize: CGFloat = 400) -> UIImage? {
        let key = cacheKey(path: path, maxSize: maxSize, fingerprint: fingerprint)
        lock.lock()
        guard let entry = entries[key] else { lock.unlock(); return nil }
        if let known = knownVersions[path], known.isKnown, known != entry.version {
            removeLocked(key: key, path: path)
            lock.unlock()
            return nil
        }
        touchLocked(key)
        lock.unlock()
        return entry.image
    }

    /// [R19.6 P6] Cache-only lookup under ANY fingerprint/size already stored
    /// for `path` (local files). Used by full-screen surfaces to put the
    /// already-cached small bitmap on screen immediately while the
    /// full-resolution load runs. Never stats, never decodes, safe from `body`.
    func anyCachedThumbnail(forPath path: String, maxSize: CGFloat? = nil) -> UIImage? {
        let suffix = ":\(path)"
        let prefix = maxSize.map { "thumb:\(Int($0)):" }
        lock.lock()
        guard let key = entries.keys.first(where: { candidate in
            candidate.hasSuffix(suffix) && !candidate.hasPrefix("data:")
                && (prefix == nil || candidate.hasPrefix(prefix!))
        }), let entry = entries[key] else { lock.unlock(); return nil }
        if let known = knownVersions[path], known.isKnown, known != entry.version {
            removeLocked(key: key, path: path)
            lock.unlock()
            return nil
        }
        touchLocked(key)
        lock.unlock()
        return entry.image
    }

    // MARK: - Async Load

    /// Load a thumbnail asynchronously.
    ///
    /// Returns immediately with a cached image if there is one. Otherwise the
    /// first caller for a key starts the decode and every later caller for the
    /// SAME key waits on that one decode — they are all called, each exactly
    /// once, with the result (nil only if the decode genuinely failed).
    @discardableResult
    func loadThumbnail(
        for path: String,
        maxSize: CGFloat = 400,
        completion: @escaping (UIImage?) -> Void
    ) -> ThumbnailRequest {
        loadThumbnail(for: path, fingerprint: nil, maxSize: maxSize, completion: completion)
    }

    /// [R19.4 P6/E3] Version-aware load used by the real chat media paths.
    ///
    /// The fingerprint is folded into the coordinator key: a request for a
    /// rewritten file never joins the in-flight decode of the previous
    /// version, and never hits its cached entry. Everything else — one decode
    /// per key, waiter fan-out, cancellation, `.fileDecode` lease, budgets —
    /// is the same path as the original overload.
    @discardableResult
    func loadThumbnail(
        for path: String,
        fingerprint: String?,
        maxSize: CGFloat = 400,
        completion: @escaping (UIImage?) -> Void
    ) -> ThumbnailRequest {
        if let cached = cachedThumbnail(for: path, fingerprint: fingerprint, maxSize: maxSize) {
            let key = cacheKey(path: path, maxSize: maxSize, fingerprint: fingerprint)
            completion(cached)
            let request = ThumbnailRequest(key: key, ticket: ThumbnailRequestCoordinator<UIImage>.Ticket(raw: 0), cache: self)
            request.markFinished()
            return request
        }

        let key = cacheKey(path: path, maxSize: maxSize, fingerprint: fingerprint)
        let joined = coordinator.join(key)
        let request = ThumbnailRequest(key: key, ticket: joined.ticket, cache: self)

        guard joined.isLeader else {
            // A decode is already running for this key: wait for its result.
            coordinator.addWaiter(key, ticket: joined.ticket) { image in
                request.markFinished()
                completion(image)
            }
            return request
        }

        coordinator.attachLeaderDelivery(key, ticket: joined.ticket) { image in
            request.markFinished()
            completion(image)
        }

        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let self, let operation, !operation.isCancelled else { return }
            // R18.1 E3: thumbnail decode is one of the app's heavy file-decode
            // jobs and now takes the shared `.fileDecode` lease (quota 2,
            // shared with read_image's off-main decode in
            // AIChatViewModel+ConcurrentTools). The OperationQueue still bounds
            // how many operations exist; this worker thread waits on `done`
            // while the detached task waits for the lease. The lease is held
            // only around the synchronous decode (no user input, no child
            // task), and no lease holder ever waits on this OperationQueue, so
            // the wait cannot deadlock. A cancelled operation skips the decode
            // after the lease arrives.
            let done = DispatchSemaphore(value: 0)
            Task.detached(priority: .userInitiated) {
                defer { done.signal() }
                _ = try? await HeavyResourceScheduler.shared.withLease(.fileDecode) {
                    guard !operation.isCancelled else { return }
                    let decoded = self.decode(path: path, maxSize: maxSize)
                    self.finishDecode(path: path, key: key, image: decoded.image, version: decoded.version)
                }
            }
            done.wait()
        }
        loadQueue.addOperation(operation)
        return request
    }

    /// Deliver a finished decode to every waiter, and store it unless the cache
    /// was invalidated (memory warning / background) while it ran.
    private func finishDecode(path: String, key: String, image: UIImage?, version: FileVersion) {
        guard version.isKnown else {
            // The file vanished (or the stat failed) while decoding: hand the
            // result to the waiters but never let it validate against a version
            // it cannot be matched to later.
            coordinator.finish(key, payload: image) { _ in }
            return
        }
        coordinator.finish(key, payload: image) { [weak self] payload in
            self?.store(image: payload, key: key, path: path, version: version)
        }
    }

    private func store(
        image: UIImage, key: String, path: String, version: FileVersion,
        fetchedAt: CFAbsoluteTime = 0, validatedEpoch: UInt64 = 0
    ) {
        let cost = Self.cost(of: image)
        lock.lock()
        let hadEntry = entries[key] != nil
        // A freshly decoded version supersedes every older entry for the same
        // path, whatever its size/fingerprint key. Entries of the SAME version
        // (other thumbnail sizes for this file) stay cached.
        let superseded = entries.keys.filter { oldKey in
            oldKey != key && oldKey.hasSuffix(":\(path)")
                && entries[oldKey].map { $0.version != version } == true
        }
        for oldKey in superseded { removeLocked(key: oldKey, path: path) }
        if !superseded.isEmpty { changeEpoch &+= 1 }
        if let old = entries[key] {
            totalCost -= old.cost
        } else {
            lru.append(key)
        }
        entries[key] = Entry(image: image, cost: cost, version: version, fetchedAt: fetchedAt,
                             validatedEpoch: validatedEpoch)
        knownVersions[path] = version
        totalCost += cost
        evictLockedIfNeeded()
        lock.unlock()
        if hadEntry || !superseded.isEmpty {
            postChange(paths: [path], all: false)
        }
    }

    private func cancel(ticket: ThumbnailRequestCoordinator<UIImage>.Ticket, key: String) {
        coordinator.cancel(ticket: ticket, key: key)
    }

    // MARK: - SwiftUI async

    /// Async version for use with SwiftUI's .task modifier.
    @MainActor
    func thumbnail(for path: String, maxSize: CGFloat = 400) async -> UIImage? {
        await thumbnail(for: path, fingerprint: nil, maxSize: maxSize)
    }

    /// [R19.4 P6/E3] Version-aware async load for SwiftUI `.task`. Cancelling
    /// the task removes this waiter without cancelling a decode that other
    /// waiters still share.
    @MainActor
    func thumbnail(for path: String, fingerprint: String?, maxSize: CGFloat = 400) async -> UIImage? {
        if let cached = cachedThumbnail(for: path, fingerprint: fingerprint, maxSize: maxSize) {
            return cached
        }
        let box = ResumeBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<UIImage?, Never>) in
                box.arm(continuation)
                if box.isCancelled {
                    box.resume(nil)
                    return
                }
                let request = loadThumbnail(for: path, fingerprint: fingerprint, maxSize: maxSize) { image in
                    box.resume(image)
                }
                box.attach(request)
                if box.isCancelled {
                    request.cancel()
                    box.resume(nil)
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// Resumes exactly one continuation, once, whichever of the decode and the
    /// task cancellation gets there first.
    private final class ResumeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<UIImage?, Never>?
        private var request: ThumbnailRequest?
        private var resumed = false
        private var cancelled = false

        func arm(_ continuation: CheckedContinuation<UIImage?, Never>) {
            lock.lock()
            self.continuation = continuation
            lock.unlock()
        }

        func attach(_ request: ThumbnailRequest) {
            lock.lock()
            self.request = request
            let alreadyCancelled = cancelled
            lock.unlock()
            if alreadyCancelled { request.cancel() }
        }

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let pending = continuation
            let alreadyResumed = resumed
            if !alreadyResumed { resumed = true; continuation = nil }
            let request = self.request
            lock.unlock()
            request?.cancel()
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

    // MARK: - Direct (for UIImage at URL)

    /// Load a thumbnail from a file URL.
    @discardableResult
    func loadThumbnail(
        for url: URL,
        fingerprint: String? = nil,
        maxSize: CGFloat = 400,
        completion: @escaping (UIImage?) -> Void
    ) -> ThumbnailRequest {
        loadThumbnail(for: url.path, fingerprint: fingerprint, maxSize: maxSize, completion: completion)
    }

    /// Sync cached lookup by URL.
    func cachedThumbnail(for url: URL, fingerprint: String? = nil, maxSize: CGFloat = 400) -> UIImage? {
        cachedThumbnail(for: url.path, fingerprint: fingerprint, maxSize: maxSize)
    }

    // MARK: - Remote HTTP(S) images

    /// [R19.5] Load a remote image through the same shared cache: the download
    /// runs under the `.network` lease, the decode (ImageIO downsample, or the
    /// AVFoundation poster branch for video URLs) runs under `.fileDecode`.
    /// Same URL + sizing requests share one download+decode via the coordinator.
    ///
    /// The entry is considered fresh for `remoteFreshnessInterval`; after that
    /// the next load revalidates with ETag / Last-Modified. A changed response
    /// replaces the entry (and supersedes older entries for that URL); a 304
    /// or a failed revalidation with a previously cached bitmap reuses it.
    @discardableResult
    func loadRemoteThumbnail(
        for url: URL,
        sizing: RemoteImageSizing = .maxPixel(400),
        completion: @escaping (UIImage?) -> Void
    ) -> ThumbnailRequest {
        let key = remoteCacheKey(url: url, sizing: sizing)
        if let cached = freshRemoteThumbnail(for: url, sizing: sizing) {
            completion(cached)
            let request = ThumbnailRequest(
                key: key, ticket: ThumbnailRequestCoordinator<UIImage>.Ticket(raw: 0), cache: self)
            request.markFinished()
            return request
        }
        let joined = coordinator.join(key)
        let request = ThumbnailRequest(key: key, ticket: joined.ticket, cache: self)
        guard joined.isLeader else {
            coordinator.addWaiter(key, ticket: joined.ticket) { image in
                request.markFinished()
                completion(image)
            }
            return request
        }
        coordinator.attachLeaderDelivery(key, ticket: joined.ticket) { image in
            request.markFinished()
            completion(image)
        }
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let self, let operation, !operation.isCancelled else { return }
            let done = DispatchSemaphore(value: 0)
            Task.detached(priority: .userInitiated) {
                defer { done.signal() }
                let result = await self.fetchRemote(url: url, key: key, sizing: sizing)
                self.finishRemoteDecode(url: url, key: key, result: result)
            }
            done.wait()
        }
        loadQueue.addOperation(operation)
        return request
    }

    /// Sync cache-only lookup for a remote image (fresh entries only; never
    /// hits the network and never blocks). Safe from SwiftUI `body`.
    func cachedRemoteThumbnail(for url: URL, sizing: RemoteImageSizing = .maxPixel(400)) -> UIImage? {
        freshRemoteThumbnail(for: url, sizing: sizing)
    }

    /// Async remote load for SwiftUI `.task` / `.compatTask`.
    @MainActor
    func remoteThumbnail(for url: URL, sizing: RemoteImageSizing = .maxPixel(400)) async -> UIImage? {
        if let cached = freshRemoteThumbnail(for: url, sizing: sizing) {
            return cached
        }
        let box = ResumeBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<UIImage?, Never>) in
                box.arm(continuation)
                if box.isCancelled {
                    box.resume(nil)
                    return
                }
                let request = loadRemoteThumbnail(for: url, sizing: sizing) { image in
                    box.resume(image)
                }
                box.attach(request)
                if box.isCancelled {
                    request.cancel()
                    box.resume(nil)
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// Invalidate a remote URL when the app knows its content changed: drops
    /// every cached size for the URL, forgets its HTTP validators and
    /// suppresses in-flight results from storing stale bytes. The next load
    /// fetches unconditionally.
    func noteRemoteResourceChanged(at url: URL) {
        let path = url.absoluteString
        lock.lock()
        remoteGenerations[path, default: 0] += 1
        changeEpoch &+= 1
        remoteValidators.removeValue(forKey: path)
        remoteLastValidationAttempt.removeValue(forKey: path)
        knownVersions.removeValue(forKey: path)
        let stale = entries.keys.filter { $0.hasSuffix(":\(path)") }
        for key in stale { removeLocked(key: key, path: path) }
        lock.unlock()
        _ = coordinator.invalidate()
        postChange(paths: [path], all: false)
    }

    // MARK: - Opening the original

    /// The untouched file behind a tile, for the preview UI the app already
    /// has (`ImagePreviewView(.file:)`, `MinisVideoFullscreenPlayer`,
    /// `QuickLook`). nil when the file is not there any more.
    ///
    /// A thumbnail is a 400 pt downsample; "open original" must never hand that
    /// to the viewer, which is why this returns the path and not the bitmap.
    func originalFileURL(for path: String) -> URL? {
        let url = URL(fileURLWithPath: path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Invalidation

    /// Drop everything and invalidate in-flight decodes so their results are
    /// delivered but not stored.
    func removeAll() {
        lock.lock()
        let count = entries.count
        entries.removeAll()
        lru.removeAll()
        knownVersions.removeAll()
        remoteValidators.removeAll()
        remoteLastValidationAttempt.removeAll()
        changeEpoch &+= 1
        totalCost = 0
        lock.unlock()
        let dropped = coordinator.invalidate()
        if count > 0 || dropped > 0 {
            ThumbnailCache.logger.info("🖼️ ThumbnailCache cleared \(count) entry(es), invalidated \(dropped) in-flight request(s)")
            postChange(paths: [], all: true)
        }
    }

    /// The app is about to write, or has just written, `path`. The next lookup
    /// misses even if the mtime has not moved yet, and the stale entry is
    /// dropped now so it cannot be shown in between.
    func noteFileRewritten(at path: String) {
        lock.lock()
        writeGenerations[path, default: 0] += 1
        knownVersions.removeValue(forKey: path)
        let stale = entries.keys.filter { $0.hasSuffix(":\(path)") }
        for key in stale { removeLocked(key: key, path: path) }
        lock.unlock()
        // A decode that began before this rewrite must not store its (possibly
        // old) bytes afterwards. Waiters still get the result they asked for;
        // a fresh request decodes the new version under the new key.
        _ = coordinator.invalidate()
        postChange(paths: [path], all: false)
    }

    /// [R19.6 P6] Called when the app returns to the foreground. Cached
    /// remote bitmaps stay visible as stale fallback, but their next appearance
    /// performs a conditional GET instead of waiting for the 60 s wall clock.
    private func handleForeground() {
        lock.lock()
        foregroundEpoch &+= 1
        changeEpoch &+= 1
        lock.unlock()
        postChange(paths: [], all: false)
    }

    /// Post invalidation on the main queue. `object` is nil so the notification
    /// never keeps the cache alive; observers filter on changedPathKey /
    /// changedPathsKey / changedAllKey.
    private func postChange(paths: [String], all: Bool) {
        let info: [String: Any] = all
            ? [Self.changedAllKey: true]
            : [Self.changedPathsKey: paths]
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: ThumbnailCache.didChangeNotification,
                                            object: nil, userInfo: info)
        }
    }

    /// [R19.4 P6/E3] App-side write counter for `path`. Folded into the loader's
    /// `FileVersion` AND usable by UI fingerprint keys (`minisMediaCacheKey`):
    /// a `file_write` / `file_edit` that leaves mtime+size unchanged still
    /// changes the key after `noteFileRewritten`, so SwiftUI `.task(id:)` and
    /// the renderer's fingerprint check refresh immediately.
    func writeGeneration(for path: String) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return writeGenerations[path] ?? 0
    }

    // MARK: - Private

    private func cacheKey(path: String, maxSize: CGFloat, fingerprint: String? = nil) -> String {
        if let fingerprint {
            return "thumb:\(Int(maxSize)):\(fingerprint):\(path)"
        }
        return "thumb:\(Int(maxSize)):\(path)"
    }

    private func remoteCacheKey(url: URL, sizing: RemoteImageSizing) -> String {
        "thumb:remote:\(sizing.token):\(url.absoluteString)"
    }

    /// Cost of the decoded bitmap as the GPU/CPU actually holds it: row bytes
    /// times rows, not `width x height x 4` (those differ whenever the rows are
    /// padded, which they usually are).
    static func cost(of image: UIImage) -> Int {
        if let cgImage = image.cgImage {
            return cgImage.bytesPerRow * cgImage.height
        }
        return Int(image.size.width * image.size.height * image.scale * image.scale * 4)
    }

    private func touchLocked(_ key: String) {
        if let index = lru.firstIndex(of: key) { lru.remove(at: index) }
        lru.append(key)
    }

    private func removeLocked(key: String, path: String) {
        if let entry = entries.removeValue(forKey: key) {
            totalCost -= entry.cost
        }
        if let index = lru.firstIndex(of: key) { lru.remove(at: index) }
        _ = path
    }

    private func evictLockedIfNeeded() {
        while entries.count > limits.countLimit || totalCost > limits.costLimit {
            guard let oldest = lru.first else { break }
            if let entry = entries.removeValue(forKey: oldest) {
                totalCost -= entry.cost
            }
            lru.removeFirst()
        }
    }

    // MARK: Remote helpers

    private func freshRemoteThumbnail(for url: URL, sizing: RemoteImageSizing) -> UIImage? {
        let key = remoteCacheKey(url: url, sizing: sizing)
        lock.lock()
        guard let entry = entries[key],
              CFAbsoluteTimeGetCurrent() - entry.fetchedAt <= Self.remoteFreshnessInterval,
              entry.validatedEpoch == foregroundEpoch else {
            lock.unlock()
            return nil
        }
        touchLocked(key)
        lock.unlock()
        return entry.image
    }

    private func remoteVersion(for path: String) -> FileVersion {
        lock.lock(); defer { lock.unlock() }
        return FileVersion(
            size: 0, modSeconds: 0, modNanoseconds: 0, inode: 0,
            writeGeneration: remoteGenerations[path] ?? 0)
    }

    /// Download (or revalidate) and decode one remote image. Remote video
    /// posters are requested directly from AVURLAsset first; non-video bytes
    /// keep the conditional URLSession path. The relevant lease covers each
    /// operation without blocking the main thread.
    private func fetchRemote(url: URL, key: String, sizing: RemoteImageSizing) async -> RemoteFetchResult {
        lock.lock()
        let staleImage = entries[key]?.image
        let storedAt = entries[key]?.fetchedAt ?? 0
        let staleEpoch = entries[key]?.validatedEpoch ?? 0
        let validators = remoteValidators[url.absoluteString]
        let epoch = foregroundEpoch
        lock.unlock()

        if let staleImage, CFAbsoluteTimeGetCurrent() - storedAt <= Self.remoteFreshnessInterval,
           staleEpoch == epoch {
            return RemoteFetchResult(image: staleImage, validators: validators, notModified: true)
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        // We do our own conditional validation against the cached bitmap;
        // URLCache must not satisfy the request with an unrevalidated body.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let validators, staleImage != nil {
            if let etag = validators.etag {
                request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            if let lastModified = validators.lastModified {
                request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
            }
        }

        let ext = url.pathExtension.lowercased()
        if Self.videoExtensions.contains(ext) {
            // Validate cached posters without downloading the movie body.
            // Origins that do not implement HEAD still get the direct AVAsset
            // attempt, followed by the compatibility GET only on failure.
            if let staleImage, let validators,
               let head = try? await HeavyResourceScheduler.shared.withLease(.network, operation: {
                   await Self.validateRemoteVideo(url: url, validators: validators)
               }) {
                if head.notModified {
                    return RemoteFetchResult(image: staleImage, validators: head.validators, notModified: true)
                }
            }
            do {
                let poster = try await HeavyResourceScheduler.shared.withLease(.network) {
                    await Self.remoteVideoPoster(url: url, maxSize: sizing.videoTargetPixelSize)
                }
                if let poster {
                    let refreshed = (try? await HeavyResourceScheduler.shared.withLease(.network, operation: {
                        await Self.remoteVideoValidators(url: url)
                    })) ?? validators
                    return RemoteFetchResult(image: poster, validators: refreshed, notModified: false)
                }
                if Task.isCancelled {
                    return RemoteFetchResult(image: staleImage, validators: nil, notModified: false)
                }
            } catch {
                // A failed / timed-out remote AVAsset request falls through to
                // the legacy full-download path below. This is compatibility
                // fallback only, not the default poster-fetch strategy.
            }
        }

        do {
            let (data, response) = try await HeavyResourceScheduler.shared.withLease(.network) {
                try await URLSession.shared.data(for: request)
            }
            guard let http = response as? HTTPURLResponse else {
                return RemoteFetchResult(image: staleImage, validators: nil, notModified: false)
            }
            if http.statusCode == 304, let staleImage {
                let refreshed = RemoteValidators(
                    etag: http.value(forHTTPHeaderField: "ETag") ?? validators?.etag,
                    lastModified: http.value(forHTTPHeaderField: "Last-Modified") ?? validators?.lastModified)
                return RemoteFetchResult(image: staleImage, validators: refreshed, notModified: true)
            }
            guard (200...299).contains(http.statusCode), !data.isEmpty else {
                return RemoteFetchResult(image: staleImage, validators: nil, notModified: false)
            }
            let refreshed = RemoteValidators(
                etag: http.value(forHTTPHeaderField: "ETag"),
                lastModified: http.value(forHTTPHeaderField: "Last-Modified"))
            let target = sizing.targetPixelSize(for: data)
            let image: UIImage?
            if Self.videoExtensions.contains(ext) {
                // AVFoundation needs a local file for a reliable poster frame:
                // stage the downloaded bytes, then decode under `.fileDecode`.
                let temp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("thumb-\(UUID().uuidString).\(ext)")
                defer { try? FileManager.default.removeItem(at: temp) }
                if (try? data.write(to: temp, options: .atomic)) != nil {
                    image = try? await HeavyResourceScheduler.shared.withLease(.fileDecode) {
                        Self.videoPoster(url: temp, maxSize: target)
                    }
                } else {
                    image = nil
                }
            } else {
                image = try? await HeavyResourceScheduler.shared.withLease(.fileDecode) {
                    Self.downsample(data: data, maxPixelSize: target) ?? UIImage(data: data)
                }
            }
            return RemoteFetchResult(image: image ?? staleImage, validators: refreshed, notModified: false)
        } catch {
            // Offline / timeout: keep showing a previously cached bitmap instead
            // of blanking the image. Validators are left untouched so the next
            // load after the freshness window retries.
            return RemoteFetchResult(image: staleImage, validators: nil, notModified: false)
        }
    }

    private func finishRemoteDecode(url: URL, key: String, result: RemoteFetchResult) {
        let path = url.absoluteString
        let version = remoteVersion(for: path)
        lock.lock()
        let epoch = foregroundEpoch
        lock.unlock()
        coordinator.finish(key, payload: result.image) { [weak self] payload in
            guard let self else { return }
            self.store(
                image: payload, key: key, path: path, version: version,
                fetchedAt: CFAbsoluteTimeGetCurrent(), validatedEpoch: epoch)
            if let validators = result.validators {
                self.lock.lock()
                self.remoteValidators[path] = validators
                self.lock.unlock()
            }
        }
    }

    private static let logger = AppLogger(category: "Thumbnails")

    /// Decode + downsample one file. Runs on the load queue, i.e. off the main
    /// thread, which is why the `stat` lives here: `body` never touches it.
    private func decode(path: String, maxSize: CGFloat) -> (image: UIImage?, version: FileVersion) {
        let url = URL(fileURLWithPath: path)
        let version = Self.fileVersion(at: path, writeGeneration: writeGeneration(for: path))
        let image = Self.loadAndDownsample(
            url: url, path: path, maxSize: maxSize, maxFallbackBytes: limits.maxFallbackBytes)
        return (image, version)
    }

    /// Off-main, so a `stat` on an unreachable mount blocks a decode thread and
    /// not the UI.
    static func fileVersion(at path: String, writeGeneration: UInt64) -> FileVersion {
        var st = stat()
        guard stat(path, &st) == 0 else { return .unknown }
        return FileVersion(
            size: Int64(st.st_size),
            modSeconds: Int64(st.st_mtimespec.tv_sec),
            modNanoseconds: Int64(st.st_mtimespec.tv_nsec),
            inode: UInt64(st.st_ino),
            writeGeneration: writeGeneration)
    }

    /// Load image from disk and downsample to maxSize.
    ///
    /// ImageIO reads incrementally and applies the EXIF orientation, which is
    /// also what gives PDF and every other thumbnailable container a first-page
    /// poster. The whole-file fallback is only for formats ImageIO cannot
    /// thumbnail and only while the file is small enough to be worth reading.
    private static func loadAndDownsample(
        url: URL, path: String, maxSize: CGFloat, maxFallbackBytes: Int
    ) -> UIImage? {
        if let image = videoPoster(url: url, maxSize: maxSize) { return image }

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSize,
        ]

        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return UIImage(cgImage: cgImage)
        }

        // Fallback for formats ImageIO will not thumbnail. Bounded: a huge file
        // is not read into memory to make a tile — the tile simply stays empty.
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)??.intValue ?? 0
        guard fileSize > 0, fileSize <= maxFallbackBytes else {
            if fileSize > maxFallbackBytes {
                logger.info("🖼️ skipped whole-file fallback for \(fileSize) byte file \(url.lastPathComponent)")
            }
            return nil
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        if let downsample = downsample(data: data, maxPixelSize: maxSize) { return downsample }
        return UIImage(data: data)
    }

    /// Video poster frame. Kept here (rather than only in the players) so a
    /// video attachment and a PDF page go through one cache and one budget.
    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "avi", "mkv", "webm"]

    private static func videoPoster(url: URL, maxSize: CGFloat) -> UIImage? {
        let ext = url.pathExtension.lowercased()
        guard videoExtensions.contains(ext) else { return nil }
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxSize, height: maxSize)
        guard let cgImage = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private static func validateRemoteVideo(
        url: URL, validators: RemoteValidators
    ) async -> (notModified: Bool, validators: RemoteValidators?)? {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let etag = validators.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let modified = validators.lastModified { request.setValue(modified, forHTTPHeaderField: "If-Modified-Since") }
        do {
            let (_, response) = try await HeavyResourceScheduler.shared.withLease(.network) {
                try await URLSession.shared.data(for: request)
            }
            guard let http = response as? HTTPURLResponse else { return nil }
            let refreshed = RemoteValidators(
                etag: http.value(forHTTPHeaderField: "ETag") ?? validators.etag,
                lastModified: http.value(forHTTPHeaderField: "Last-Modified") ?? validators.lastModified)
            if http.statusCode == 304 { return (true, refreshed) }
            guard (200...299).contains(http.statusCode) else { return nil }
            return (false, refreshed)
        } catch {
            return nil
        }
    }

    private static func remoteVideoValidators(url: URL) async -> RemoteValidators? {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (_, response) = try? await HeavyResourceScheduler.shared.withLease(.network, operation: {
            try await URLSession.shared.data(for: request)
        }),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else { return nil }
        return RemoteValidators(
            etag: http.value(forHTTPHeaderField: "ETag"),
            lastModified: http.value(forHTTPHeaderField: "Last-Modified"))
    }

    /// Fetch one remote poster without first downloading the movie into a
    /// `Data`. AVAssetImageGenerator performs the necessary HTTP range reads.
    /// The callback API is available on the app's iOS 15 deployment target;
    /// cancellation and a 30-second watchdog both cancel outstanding reads.
    private static func remoteVideoPoster(url: URL, maxSize: CGFloat) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxSize, height: maxSize)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 20)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 20)

        let relay = VideoPosterCancellationRelay()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let gate = VideoPosterContinuation(continuation, generator: generator)
                relay.install(gate)
                guard !gate.isFinished else { return }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30) {
                    gate.finish(nil)
                }
                generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: .zero)]) {
                    _, cgImage, _, result, _ in
                    if result == .succeeded, let cgImage {
                        gate.finish(UIImage(cgImage: cgImage))
                    } else {
                        gate.finish(nil)
                    }
                }
            }
        } onCancel: {
            relay.cancel()
        }
    }

    /// Ensures timeout and AVFoundation callback can resume the continuation
    /// at most once. `finish(nil)` cancels generator work when the watchdog wins.
    private final class VideoPosterContinuation {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<UIImage?, Never>?
        private weak var generator: AVAssetImageGenerator?

        init(_ continuation: CheckedContinuation<UIImage?, Never>, generator: AVAssetImageGenerator) {
            self.continuation = continuation
            self.generator = generator
        }

        func finish(_ image: UIImage?) {
            lock.lock()
            guard let continuation else { lock.unlock(); return }
            self.continuation = nil
            lock.unlock()
            if image == nil { generator?.cancelAllCGImageGeneration() }
            continuation.resume(returning: image)
        }

        var isFinished: Bool {
            lock.lock(); defer { lock.unlock() }
            return continuation == nil
        }
    }

    /// Cancellation may race continuation installation; this relay remembers
    /// early cancellation and completes the one-shot continuation immediately.
    private final class VideoPosterCancellationRelay {
        private let lock = NSLock()
        private var cancelled = false
        private var gate: VideoPosterContinuation?

        func install(_ gate: VideoPosterContinuation) {
            lock.lock()
            let wasCancelled = cancelled
            self.gate = gate
            lock.unlock()
            if wasCancelled { gate.finish(nil) }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let gate = self.gate
            lock.unlock()
            gate?.finish(nil)
        }
    }

    /// Data-based downsample for the fallback path.
    private static func downsample(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

// BEGIN ThumbnailRequestCoordinator
/// [T-thumbnail-request-coordination] One decode per key, every waiter served.
///
/// Pure coordination, no UIKit and no I/O — deliberately in its own block so it
/// can be compiled and executed on its own (`R18CachePolicyTests`). The cache
/// owns the decode; this owns only the bookkeeping of who is waiting.
///
/// Invariants, all of which the tests pin:
///  * `join` returns `isLeader == true` exactly for the first caller of a key
///    while nothing is in flight, and `false` for every later one.
///  * A waiter is called AT MOST once, and a cancelled waiter is never called.
///  * `finish` calls EVERY live waiter, even after `invalidate()`. Invalidation
///    suppresses the STORE callback, not the delivery: the waiters asked for an
///    image before the memory warning and are still holding a live view.
///  * After `invalidate()`, a decode that was already running cannot store; the
///    generation it captured no longer matches.
final class ThumbnailRequestCoordinator<Payload> {
    struct Ticket: Hashable {
        fileprivate let raw: UInt64
    }

    private struct Pending {
        var waiters: [Ticket: (Payload?) -> Void]
        var leaderDelivery: ((Payload?) -> Void)?
        var generation: UInt64
    }

    private var pending: [String: Pending] = [:]
    private var nextTicket: UInt64 = 1
    private var generation: UInt64 = 0
    private let lock = NSLock()

    /// Join the request for `key`. `isLeader` false means a decode is already
    /// running and this caller will be called by `finish`.
    func join(_ key: String) -> (ticket: Ticket, isLeader: Bool) {
        lock.lock(); defer { lock.unlock() }
        let ticket = Ticket(raw: nextTicket)
        nextTicket &+= 1
        if let existing = pending[key] {
            // A waiter only — it must be registered by `addWaiter` so the caller
            // can decide whether it is still interested.
            _ = existing
            return (ticket, false)
        }
        pending[key] = Pending(
            waiters: [:], leaderDelivery: nil, generation: generation)
        return (ticket, true)
    }

    /// [R19.6 P6] A ticket for a cache-hit request that is already finished and
    /// was never registered (byte-backed decode cache in NativeMediaImageCache).
    static func completedTicket() -> Ticket { Ticket(raw: 0) }

    /// Register the leader's own callback.
    func attachLeaderDelivery(_ key: String, ticket: Ticket, _ delivery: @escaping (Payload?) -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard var entry = pending[key] else { return }
        entry.leaderDelivery = delivery
        pending[key] = entry
        _ = ticket
    }

    /// Register a non-leader waiter.
    func addWaiter(_ key: String, ticket: Ticket, _ delivery: @escaping (Payload?) -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard var entry = pending[key] else { return }
        entry.waiters[ticket] = delivery
        pending[key] = entry
    }

    /// The leader finished. `store` runs only when the generation captured at
    /// `join` still matches — i.e. no `invalidate()` in between. Every live
    /// waiter (and the leader's own delivery) is called exactly once.
    ///
    /// Returns how many callbacks were delivered.
    @discardableResult
    func finish(_ key: String, payload: Payload?, store: (Payload) -> Void) -> Int {
        lock.lock()
        guard let entry = pending.removeValue(forKey: key) else {
            lock.unlock()
            return 0
        }
        let canStore = entry.generation == generation && payload != nil
        let callbacks: [(Payload?) -> Void] = Array(entry.waiters.values)
            + (entry.leaderDelivery.map { [$0] } ?? [])
        lock.unlock()

        if canStore, let payload { store(payload) }
        for callback in callbacks { callback(payload) }
        return callbacks.count
    }

    /// Abandon one waiter. Its callback is never invoked afterwards.
    ///
    /// A cancelled LEADER hands its delivery away: the decode keeps running (it
    /// is shared), but whoever remains becomes the one that stores the result.
    func cancel(ticket: Ticket, key: String) {
        lock.lock()
        guard var entry = pending[key] else { lock.unlock(); return }
        if entry.waiters.removeValue(forKey: ticket) != nil {
            pending[key] = entry
            lock.unlock()
            return
        }
        // The ticket is the leader's.
        entry.leaderDelivery = nil
        pending[key] = entry
        lock.unlock()
    }

    /// Everything in flight is now stale. Returns the number of keys affected.
    ///
    /// Deliberately does NOT drop the pending entries: their waiters still need
    /// their callbacks. It only makes them unable to store.
    @discardableResult
    func invalidate() -> Int {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1
        return pending.count
    }

    // MARK: Introspection (tests and diagnostics only)

    var pendingKeys: [String] {
        lock.lock(); defer { lock.unlock() }
        return pending.keys.sorted()
    }

    func waiterCount(_ key: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        guard let entry = pending[key] else { return 0 }
        return entry.waiters.count + (entry.leaderDelivery == nil ? 0 : 1)
    }

    var currentGeneration: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return generation
    }
}
// END ThumbnailRequestCoordinator
