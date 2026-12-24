import AVFoundation
import Foundation
import ImageIO
import UIKit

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
    }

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

    private func store(image: UIImage, key: String, path: String, version: FileVersion) {
        let cost = Self.cost(of: image)
        lock.lock()
        // A freshly decoded version supersedes every older fingerprint-keyed
        // entry for the same path; drop them now so they cannot linger in the
        // LRU budget.
        let superseded = entries.keys.filter { $0 != key && $0.hasSuffix(":\(path)") }
        for oldKey in superseded { removeLocked(key: oldKey, path: path) }
        if let old = entries[key] {
            totalCost -= old.cost
        } else {
            lru.append(key)
        }
        entries[key] = Entry(image: image, cost: cost, version: version)
        knownVersions[path] = version
        totalCost += cost
        evictLockedIfNeeded()
        lock.unlock()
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
        totalCost = 0
        lock.unlock()
        let dropped = coordinator.invalidate()
        if count > 0 || dropped > 0 {
            ThumbnailCache.logger.info("🖼️ ThumbnailCache cleared \(count) entry(es), invalidated \(dropped) in-flight request(s)")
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
    private static func videoPoster(url: URL, maxSize: CGFloat) -> UIImage? {
        let ext = url.pathExtension.lowercased()
        guard ["mp4", "mov", "m4v", "avi", "mkv", "webm"].contains(ext) else { return nil }
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxSize, height: maxSize)
        guard let cgImage = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return nil }
        return UIImage(cgImage: cgImage)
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
