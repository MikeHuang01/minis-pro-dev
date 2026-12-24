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
    }

    func image(for key: String) -> UIImage? { cache.object(forKey: key as NSString) }
    func set(_ image: UIImage, for key: String) { cache.setObject(image, forKey: key as NSString) }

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
