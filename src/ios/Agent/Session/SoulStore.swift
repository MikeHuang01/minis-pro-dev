import Foundation
import SwiftUI
import UIKit

/// Device-local user profile used by Soul prompts and the share-sheet contact.
/// Deliberately separate from SOUL.md and iCloud sync.
struct SoulUserProfile: Equatable {
    var shareSheetContact: Bool
    var userName: String
    var userCall: String
    var userIcon: String
}

/// [T-soul-custom-icon] Encode/decode for the Soul identity icon when the
/// user picks an image rather than an emoji.
///
/// Lives in this file rather than its own because `Agent/Session` is a plain
/// Xcode group, not a synchronized one — a new file there means editing
/// `project.pbxproj`, which several sessions contend over.
enum SoulIconImage {
    /// Rendered edge, in points, of the largest surface that shows the icon
    /// (the Soul Settings preview card; the chat header draws it at 18pt).
    static let renderPoints: CGFloat = 32
    /// Stored edge in pixels — the render size at @3x, so the icon is crisp
    /// on every current device and never larger than it needs to be.
    static let storedPixels: CGFloat = renderPoints * 3

    private static let prefix = "data:image/png;base64,"

    static func isDataURI(_ s: String) -> Bool { s.hasPrefix(prefix) }

    /// Why an image was refused.
    ///
    /// [T-soul-icon-opaque-rounded] `opaque` is gone. It used to reject any
    /// image without an alpha channel, on the reasoning that an unframed
    /// opaque rectangle reads as a broken tile. That reasoning was about
    /// PRESENTATION, and it is now handled where it belongs: `SoulIconView`
    /// clips every image to a rounded rectangle, so a JPEG or a flattened PNG
    /// renders as a normal small avatar. Keeping the refusal would have meant
    /// turning away the majority of images a user might pick, to solve a
    /// problem the renderer already solves.
    enum RejectionReason: Error {
        case unreadable
    }

    /// Normalize a picked image into the stored form: square, downscaled,
    /// PNG, base64 data URI.
    ///
    /// Accepts opaque and transparent images alike — anything UIKit can
    /// decode. Re-encoding to PNG regardless keeps one stored format (so
    /// `isDataURI`'s single prefix stays valid) and preserves alpha when the
    /// source had it.
    static func encode(_ image: UIImage) -> Result<String, RejectionReason> {
        guard image.cgImage != nil else { return .failure(.unreadable) }

        let square = squareCropped(image)
        // Square and bounded: the chat header's row height is a hardcoded
        // layout estimate (28pt), so a non-square icon there would fight the
        // measured height. Cropping here means every consumer can assume 1:1.
        let side = min(storedPixels, max(square.size.width, square.size.height) * square.scale)
        let target = CGSize(width: side, height: side)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1              // size is already in pixels
        format.opaque = false         // preserve alpha
        let scaled = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            square.draw(in: CGRect(origin: .zero, size: target))
        }

        guard let png = scaled.pngData() else { return .failure(.unreadable) }
        return .success(prefix + png.base64EncodedString())
    }

    /// Decode a stored data URI back to an image. Returns nil for an emoji
    /// value or anything malformed, so callers can fall back to text.
    ///
    /// [R19.6 P6] Synchronous compatibility API for NON-UI consumers (contact
    /// donation). Display surfaces use `cachedDecode` (cache-only, safe in
    /// `body`) plus `loadShared` (async, shared bounded decode with the
    /// `.fileDecode` lease). A sync decode mirrors its result into the shared
    /// byte-backed cache so both paths agree.
    static func decode(_ value: String) -> UIImage? {
        guard isDataURI(value) else { return nil }
        let b64 = String(value.dropFirst(prefix.count))
        guard let data = Data(base64Encoded: b64) else { return nil }
        guard let image = UIImage(data: data) else { return nil }
        NativeMediaImageCache.shared.storeSharedDecodedImage(image, for: sharedCacheKey(value))
        return image
    }

    /// [R19.6 P6] Deterministic cache key for a stored icon data URI.
    static func fingerprint(of value: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return "soulicon-\(value.utf8.count)-\(String(hash, radix: 16))"
    }

    static func sharedCacheKey(_ value: String) -> String {
        "data:\(Int(storedPixels)):\(fingerprint(of: value))"
    }

    /// [R19.6 P6] Cache-only lookup (never decodes). Safe inside `body`.
    static func cachedDecode(_ value: String) -> UIImage? {
        guard isDataURI(value) else { return nil }
        return NativeMediaImageCache.shared.cachedSharedDecodedImage(for: sharedCacheKey(value))
    }

    /// [R19.6 P6] Async shared decode: coalesced per icon content, bounded by
    /// the shared decode queue and charged to the `.fileDecode` lease; a task
    /// cancelled on disappear stops waiting without cancelling other waiters.
    @MainActor
    static func loadShared(_ value: String) async -> UIImage? {
        guard isDataURI(value), let data = pngData(from: value) else { return nil }
        if let cached = NativeMediaImageCache.shared.cachedSharedDecodedImage(for: sharedCacheKey(value)) {
            return cached
        }
        return await loadSharedDecodedImage(
            data: data, fingerprint: fingerprint(of: value), maxPixelSize: storedPixels)
    }

    /// [T-soul-icon-sidecar] The sidecar filename stored in `icon:` when the
    /// icon is an image. A bare filename, not a path — it always sits next to
    /// SOUL.md, and a relative name keeps the yaml portable across the
    /// app-container UUID changes that make absolute paths worthless.
    static let sidecarName = "SOUL.icon.png"

    /// True when `value` names the sidecar file rather than holding bytes.
    static func isSidecarRef(_ s: String) -> Bool { s == sidecarName }

    /// Raw PNG bytes behind a stored data URI, or nil if not a data URI.
    static func pngData(from dataURI: String) -> Data? {
        guard isDataURI(dataURI) else { return nil }
        return Data(base64Encoded: String(dataURI.dropFirst(prefix.count)))
    }

    /// Wrap raw PNG bytes back into the canonical stored data URI.
    static func dataURI(fromPNG data: Data) -> String {
        prefix + data.base64EncodedString()
    }

    /// Centre-crop to 1:1, keeping the shorter edge.
    private static func squareCropped(_ image: UIImage) -> UIImage {
        let w = image.size.width, h = image.size.height
        guard w != h, w > 0, h > 0 else { return image }
        let side = min(w, h)
        let origin = CGPoint(x: (w - side) / 2, y: (h - side) / 2)

        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side),
                                       format: format).image { _ in
            image.draw(at: CGPoint(x: -origin.x, y: -origin.y))
        }
    }
}

/// [T-soul-icon-config-images] Turns whatever `minis-config set soul.icon`
/// was given into a stored icon value, so the tool and the Settings picker
/// end up applying the SAME rules.
///
/// The picker path is `SoulIconImage.encode` and nothing here re-implements
/// it: every image source below decodes to a `UIImage` and then goes through
/// that one function, so alpha rejection, square cropping, the 96px cap and
/// PNG re-encoding are shared by construction rather than by copy.
///
/// Why resolution happens HERE and not in the field's `writer`:
/// `ConfigField.write` is synchronous and `@MainActor`, but an https source
/// has to be downloaded. `ConfigOffloadBridge.performWriteBatch` is already
/// `async`, so the bridge resolves the source to a finished data URI during
/// the resolve phase — before the confirmation sheet — and the writer stays
/// synchronous and network-free. That also means the user confirms a change
/// whose image has already been fetched and validated: the sheet cannot
/// promise something the write then fails to deliver.
enum SoulIconSource {
    /// Ceiling on what any source may expand to in memory before decoding.
    /// Generous next to a real icon (a 96px PNG is ~1-4 KB) and small enough
    /// that a hostile or mistaken input cannot exhaust memory.
    static let maxSourceBytes = 8 * 1024 * 1024

    /// Hard cap on the base64 text accepted as a literal argument. Bounds the
    /// tool-call payload itself, before any decoding happens.
    static let maxInlineBase64Chars = 12 * 1024 * 1024

    /// Wall-clock budget for an http(s) fetch.
    static let downloadTimeout: TimeInterval = 15

    /// Cap on the stored data URI. Mirrors Android's
    /// `SoulIcon.MAX_DATA_URI_CHARS` — the value syncs between platforms, so
    /// a value one side would refuse to load must not be storable on the other.
    static let maxStoredChars = 64 * 1024

    enum SourceError: LocalizedError {
        case tooLarge(String)
        case notAnImage(String)
        case unreadable
        case notFound(String)
        case outsideAllowedDirs(String)
        case badURL(String)
        case blockedHost(String)
        case httpStatus(Int)
        case network(String)
        case storedTooLarge(Int)

        var errorDescription: String? {
            switch self {
            case .tooLarge(let what):
                return "\(what) — the limit is \(maxSourceBytes / 1024 / 1024) MB"
            case .notAnImage(let detail):
                return "that isn't a decodable image (\(detail))"
            case .unreadable:
                return "the image could not be re-encoded"
            case .notFound(let p):
                return "no file at \(p)"
            case .outsideAllowedDirs(let p):
                return "\(p) is outside the directories this tool may read. "
                     + "Use a minis:// URL (e.g. minis://attachments/icon.png) "
                     + "or a path under the session's minis directories."
            case .badURL(let s):
                return "couldn't parse '\(s)' as an image source"
            case .blockedHost(let h):
                return "refusing to fetch from '\(h)': only public http(s) "
                     + "hosts are allowed"
            case .httpStatus(let code):
                return "the server returned HTTP \(code)"
            case .network(let msg):
                return "download failed: \(msg)"
            case .storedTooLarge(let n):
                return "the encoded icon is \(n) chars, over the \(maxStoredChars) limit"
            }
        }
    }

    /// True when `raw` should be treated as an image source rather than as an
    /// emoji. Deliberately generous: anything that is clearly not a one-glyph
    /// emoji gets routed here so the user sees a real diagnostic instead of
    /// "icon must be a single emoji".
    static func looksLikeImageSource(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return false }
        if s.hasPrefix("data:") { return true }
        if s.hasPrefix("minis://") { return true }
        if s.hasPrefix("http://") || s.hasPrefix("https://") { return true }
        if s.hasPrefix("/") || s.hasPrefix("~/") { return true }
        // A bare base64 blob: long, and only base64 characters. The length
        // floor keeps short emoji/text from being misread as base64.
        if s.count > 64, isProbablyBareBase64(s) { return true }
        return false
    }

    /// Resolve any accepted source to a stored `data:image/png;base64,…` URI.
    /// Never returns a path or a remote URL: an address is an import source
    /// only, so a cleaned-up attachment or a different device cannot leave the
    /// icon dangling.
    static func resolveToDataURI(_ raw: String) async throws -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // Already stored form — re-encode anyway rather than trusting it, so a
        // hand-written data URI gets the same alpha/size treatment as a picked
        // image and cannot smuggle in an oversized or opaque payload.
        let data: Data
        if s.hasPrefix("data:") {
            data = try decodeDataURI(s)
        } else if s.hasPrefix("minis://") {
            data = try readMinisURL(s)
        } else if s.hasPrefix("http://") || s.hasPrefix("https://") {
            data = try await download(s)
        } else if s.hasPrefix("/") || s.hasPrefix("~/") {
            data = try readLocalPath(s)
        } else if isProbablyBareBase64(s) {
            guard s.count <= maxInlineBase64Chars else {
                throw SourceError.tooLarge("the base64 argument is \(s.count) chars")
            }
            guard let d = Data(base64Encoded: s, options: [.ignoreUnknownCharacters]) else {
                throw SourceError.notAnImage("not valid base64")
            }
            data = d
        } else {
            throw SourceError.badURL(s)
        }

        guard data.count <= maxSourceBytes else {
            throw SourceError.tooLarge("the image is \(data.count / 1024) KB")
        }
        // [R19.6 P6] Import decode goes through the shared byte-backed decode
        // cache (ImageIO downsample + `.fileDecode` lease + coalescing).
        guard let image = await loadSharedDecodedImage(
            data: data, fingerprint: "soulicon-import-\(mediaContentFingerprint(data))",
            maxPixelSize: SoulIconImage.storedPixels * 5) else {
            throw SourceError.notAnImage("\(data.count) bytes that no image decoder accepted")
        }

        // The shared rules. Not reimplemented — this is the picker's function.
        switch SoulIconImage.encode(image) {
        case .failure(.unreadable): throw SourceError.unreadable
        case .success(let uri):
            guard uri.count <= maxStoredChars else {
                throw SourceError.storedTooLarge(uri.count)
            }
            return uri
        }
    }

    // MARK: - Sources

    private static func decodeDataURI(_ s: String) throws -> Data {
        guard s.count <= maxInlineBase64Chars else {
            throw SourceError.tooLarge("the data URI is \(s.count) chars")
        }
        guard let comma = s.firstIndex(of: ",") else {
            throw SourceError.notAnImage("malformed data URI (no comma)")
        }
        let meta = String(s[s.startIndex..<comma])
        guard meta.contains(";base64") else {
            throw SourceError.notAnImage("only base64 data URIs are supported")
        }
        let b64 = String(s[s.index(after: comma)...])
        guard let d = Data(base64Encoded: b64, options: [.ignoreUnknownCharacters]) else {
            throw SourceError.notAnImage("the data URI payload is not valid base64")
        }
        return d
    }

    /// `minis://` goes through the app's own resolver, which is what enforces
    /// session scoping — this must not reach into another session's files.
    private static func readMinisURL(_ s: String) throws -> Data {
        guard let url = URL(string: s) else { throw SourceError.badURL(s) }
        guard let fileURL = AIChatViewModel.resolveMinisURL(url) else {
            throw SourceError.notFound(s)
        }
        return try readFile(at: fileURL, label: s)
    }

    /// A raw filesystem path is accepted only inside the minis persistent
    /// tree. Everything else in the container (Keychain-adjacent plists, other
    /// apps' shared data, the rootfs) stays unreadable through this tool.
    private static func readLocalPath(_ s: String) throws -> Data {
        let expanded = (s as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        guard let root = containingAllowedRoot(for: url) else {
            throw SourceError.outsideAllowedDirs(expanded)
        }
        _ = root
        return try readFile(at: url, label: expanded)
    }

    /// Canonical containment: resolve BOTH sides through the filesystem before
    /// comparing, so a symlink inside an allowed directory cannot point out of
    /// it, and so /var vs /private/var does not produce a false mismatch.
    /// Same construction as `BackupZipExtractor.safeDestination`.
    private static func containingAllowedRoot(for url: URL) -> URL? {
        let target = url.standardizedFileURL.resolvingSymlinksInPath().path
        for root in allowedRoots() {
            let base = root.standardizedFileURL.resolvingSymlinksInPath().path
            if target == base || target.hasPrefix(base + "/") { return root }
        }
        return nil
    }

    /// The directories a config-driven read may touch. Session-scoped dirs use
    /// the ACTIVE session only, matching `resolveMinisURL`'s isolation rule.
    private static func allowedRoots() -> [URL] {
        var roots: [URL] = [
            AIChatViewModel.minisSkillsPersistentDir,
            AIChatViewModel.minisMemoryPersistentDir,
            AIChatViewModel.minisSharedPersistentDir,
        ]
        if let sid = AIChatViewModel.activeSessionId {
            roots.append(AIChatViewModel.minisPersistentBase
                .appendingPathComponent(sid, isDirectory: true))
        }
        return roots
    }

    private static func readFile(at url: URL, label: String) throws -> Data {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            throw SourceError.notFound(label)
        }
        // Check the size on the way in: reading first and measuring after
        // would already have spent the memory this cap exists to protect.
        if let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int),
           size > maxSourceBytes {
            throw SourceError.tooLarge("\(label) is \(size / 1024 / 1024) MB")
        }
        guard let data = fm.contents(atPath: url.path) else {
            throw SourceError.notFound(label)
        }
        return data
    }

    // MARK: - http(s)

    /// Fetch an image over http(s) with an allow-list, a deadline and a size
    /// cap. The host checks are anti-SSRF: this runs on behalf of a model, so
    /// a URL it invents must not become a probe of the LAN or of link-local
    /// metadata endpoints.
    private static func download(_ s: String) async throws -> Data {
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased() else {
            throw SourceError.badURL(s)
        }
        guard scheme == "http" || scheme == "https" else {
            throw SourceError.badURL(s)
        }
        guard let host = url.host, !host.isEmpty else { throw SourceError.badURL(s) }
        guard !isBlockedHost(host) else { throw SourceError.blockedHost(host) }

        var req = URLRequest(url: url)
        req.timeoutInterval = downloadTimeout
        req.httpMethod = "GET"
        req.setValue("image/*", forHTTPHeaderField: "Accept")

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = downloadTimeout
        cfg.timeoutIntervalForResource = downloadTimeout
        cfg.httpCookieStorage = nil          // no ambient credentials
        cfg.urlCredentialStorage = nil
        // [FEAT-261021-14] Follows the ambient route tag (default route when
        // called outside NetworkSessionFactory.withProvider).
        let session = NetworkSessionFactory.makeSession(tag: NetworkSessionFactory.ambientTag, config: cfg)
        defer { session.invalidateAndCancel() }

        let data: Data, response: URLResponse
        do {
            (data, response) = try await HeavyResourceScheduler.shared.withLease(.network) {
                try await session.compat14Data(for: req)
            }
        } catch {
            throw SourceError.network(error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse {
            guard (200...299).contains(http.statusCode) else {
                throw SourceError.httpStatus(http.statusCode)
            }
            // A redirect could have landed somewhere private; re-check.
            if let finalHost = http.url?.host, isBlockedHost(finalHost) {
                throw SourceError.blockedHost(finalHost)
            }
        }
        guard data.count <= maxSourceBytes else {
            throw SourceError.tooLarge("the download is \(data.count / 1024) KB")
        }
        // MIME is advisory only — the real check is whether it decodes, which
        // the caller does next. A server that mislabels a valid PNG should
        // still work; a server that sends HTML will fail at decode with a
        // clearer message than a MIME mismatch would give.
        return data
    }

    /// Loopback, link-local, and RFC1918 space, plus the metadata addresses.
    /// Literal-IP matching only: resolving a hostname here would be a TOCTOU
    /// race against the connection's own resolution, so hostnames are allowed
    /// and the URLSession is instead denied ambient credentials.
    static func isBlockedHost(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h == "localhost" || h.hasSuffix(".localhost") || h.hasSuffix(".local") { return true }
        if h == "::1" || h == "0:0:0:0:0:0:0:1" { return true }
        // IPv6 unique-local / link-local
        if h.hasPrefix("fc") || h.hasPrefix("fd") || h.hasPrefix("fe80:") { return true }

        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, let a = Int(parts[0]), let b = Int(parts[1]),
              Int(parts[2]) != nil, Int(parts[3]) != nil else {
            return false        // a hostname, not a literal IPv4
        }
        switch a {
        case 0, 10, 127: return true                    // this-network, private, loopback
        case 169 where b == 254: return true            // link-local + AWS/GCP metadata
        case 172 where (16...31).contains(b): return true
        case 192 where b == 168: return true
        case 100 where (64...127).contains(b): return true  // CGNAT
        default: return false
        }
    }

    private static func isProbablyBareBase64(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=\n\r")
        return s.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

/// [T-soul-custom-icon] The Soul identity icon, rendered the same way
/// everywhere it appears.
///
/// Shared so every surface (Soul Settings preview at 32pt, the settings
/// picker sheet, chat turn header at 18pt) cannot drift apart: they differ
/// only in `size`. The image branch is drawn 1:1 — `encode` already
/// guaranteed a square, so this cannot distort.
///
/// [T-soul-icon-opaque-rounded] The image clip is a CONTINUOUS ROUNDED
/// RECTANGLE, and that is the single place the shape is decided. Since
/// opaque images are now accepted, the renderer is what stops a JPEG from
/// reading as a hard-edged tile — so the corner treatment has to live in the
/// shared component, not at each call site, or one surface would inevitably
/// miss it.
///
/// Rounded rather than a circle: at 18pt a circular mask eats the corners of
/// a small avatar (logos and faces lose noticeably more), and the request was
/// explicitly for a soft edge, not a crop to round. The radius scales with
/// `size` so the 18pt header and the 32pt card look like the same shape
/// rather than one looking markedly boxier than the other.
struct SoulIconView: View {
    let icon: String
    let size: CGFloat
    /// Gradient used for the default sparkle in the chat header. Nil renders
    /// the plain emoji glyph, which is what the settings card wants.
    var sparkleGradient: LinearGradient? = nil
    /// Explicit corner radius, overriding the proportional default. The chat
    /// header pins its own value so the shape stays where it was tuned by eye
    /// rather than drifting whenever `size` is adjusted.
    var cornerRadius: CGFloat? = nil
    /// [R19.6 P6] Decoded bitmap + shared-cache invalidation relay. The icon
    /// never decodes synchronously in `body`: a cache hit is shown at once and
    /// a miss loads asynchronously through the shared byte-backed decode cache.
    @State private var loadedImage: UIImage?
    @StateObject private var cacheRelay = MediaCacheInvalidationRelay(pathFilter: nil)

    /// ~22% of the edge: iOS's own app-icon "squircle" proportion, which
    /// reads as rounded at small sizes without rounding away image content.
    static func cornerRadius(for size: CGFloat) -> CGFloat { size * 0.22 }

    private var resolvedCornerRadius: CGFloat {
        cornerRadius ?? Self.cornerRadius(for: size)
    }

    var body: some View {
        Group {
            if let image = loadedImage ?? SoulIconImage.cachedDecode(icon) {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: resolvedCornerRadius,
                                                style: .continuous))
            } else if icon.isEmpty, let gradient = sparkleGradient {
                // Default: keep the SF Symbol so the chat header's existing
                // gradient treatment is untouched for users who never set one.
                Image(systemName: CompatSymbol.resolve("sparkles"))
                    .font(.system(size: size, weight: .semibold))
                    .compatForegroundStyle(gradient)
            } else if SoulIconImage.isDataURI(icon) {
                // Image icon whose shared decode is still in flight: neutral
                // placeholder (never render the raw data URI as text).
                Color.clear
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: resolvedCornerRadius,
                                                style: .continuous))
            } else {
                // A user-chosen emoji, or the default sparkle where no gradient
                // was requested.
                Text(icon.isEmpty ? "✨" : icon)
                    .font(.system(size: size))
            }
        }
        .compatTask(id: "\(icon)|\(cacheRelay.generation)") {
            await loadSharedIconIfNeeded()
        }
    }

    @MainActor
    private func loadSharedIconIfNeeded() async {
        guard SoulIconImage.isDataURI(icon) else {
            loadedImage = nil
            return
        }
        let image = await SoulIconImage.loadShared(icon)
        guard !Task.isCancelled else { return }
        loadedImage = image
    }
}

/// Persistent personality/identity file living alongside GLOBAL.md and the
/// daily memory logs. Two-part format: YAML frontmatter (delimited by `---`)
/// followed by a Markdown body. The body is injected as Layer 1 of the
/// system prompt; the `name` / `emoji` fields drive the chat bubble header.
struct SoulMetadata: Equatable {
    var name: String
    /// Raw `emoji` value parsed from SOUL.md. Preserved on disk for
    /// backward compatibility but NOT shown anywhere in the UI: the chat
    /// bubble header and Soul Settings preview always render
    /// `displayEmoji` (a fixed sparkles glyph). User-customized emoji
    /// was removed; this field is round-tripped untouched if the file
    /// already has one.
    var emoji: String
    var style: String
    /// `"auto"`, `"zh"`, `"en"`, or any free-form tag.
    var lang: String

    /// [T-soul-custom-icon] User-chosen identity icon. Either a short
    /// literal (an emoji) or a `data:image/png;base64,…` URI produced by
    /// `SoulIconImage.encode`. Empty means "use the default sparkle".
    ///
    /// This lives in SOUL.md frontmatter, NOT in the body, and that is
    /// load-bearing: `identitySection()` builds the system prompt from a
    /// fixed whitelist (`name` / `style` / body) and never serializes
    /// frontmatter wholesale, so a ~20 KB data URI here costs zero prompt
    /// tokens. Putting it in the body would both burn context and count
    /// against the body length limit.
    var icon: String

    /// The icon shown in every UI surface (chat bubble header, Soul
    /// Settings preview card): the user's `icon` when set, else the
    /// canonical sparkle.
    ///
    /// `emoji` is deliberately NOT consulted. That field belongs to the
    /// removed pre-2026-05 customization (see its comment); reviving it
    /// implicitly would resurrect a value users last set under different
    /// UI they may not remember. `icon` is opt-in from a fresh choice.
    var displayIcon: String { icon.isEmpty ? "✨" : icon }

    /// True when `icon` holds an image rather than a text glyph, i.e. the
    /// UI must decode it instead of rendering it as a `Text`.
    var iconIsImage: Bool { SoulIconImage.isDataURI(icon) }

    /// Retained so existing call sites keep compiling and keep meaning
    /// "the fixed sparkle". Prefer `displayIcon`.
    var displayEmoji: String { "✨" }

    static let `default` = SoulMetadata(
        name: "Minis Pro",
        // Default emoji is intentionally empty — the UI uses the fixed
        // `displayEmoji` sparkle and serialize() no longer writes the
        // `emoji:` line. Kept on the struct only so the parser can
        // round-trip an `emoji: "..."` line that survives in an old
        // user-authored SOUL.md (next save will drop it on disk too).
        emoji: "",
        // Default style is also empty so the user fills it in themselves
        // (UI shows a placeholder hint). Avoids shipping an opinionated
        // baseline that users have to first delete before authoring their
        // own.
        style: "",
        lang: "auto",
        // No icon by default — `displayIcon` falls back to the sparkle, so
        // an untouched SOUL.md serializes without an `icon:` line at all.
        icon: ""
    )
}

/// Result of parsing a SOUL.md file. `body` is the Markdown body with
/// frontmatter stripped (trimmed of leading newlines).
struct SoulFile: Equatable {
    var metadata: SoulMetadata
    var body: String
}

enum SoulMDParser {

    /// Parse a SOUL.md file content into metadata + body. When the file has
    /// no frontmatter, the entire text is treated as body and metadata
    /// falls back to default. Designed to be lossless enough that
    /// `serialize(parse(s)) == s` for files this app writes itself.
    static func parse(_ source: String) -> SoulFile {
        let trimmedLeading = source.drop(while: { $0 == "\n" || $0 == "\r" })
        // Frontmatter must start with "---" on its own line and end with
        // another "---" on its own line. Otherwise return as plain body.
        guard trimmedLeading.hasPrefix("---") else {
            return SoulFile(metadata: .default, body: source)
        }
        let lines = String(trimmedLeading).components(separatedBy: "\n")
        // First line is the opening "---". Find the matching closing "---".
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let closeIdx = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" })
        else {
            return SoulFile(metadata: .default, body: source)
        }
        let frontmatterLines = Array(lines[1..<closeIdx])
        let bodyLines = Array(lines[(closeIdx + 1)...])
        let body = bodyLines.joined(separator: "\n").drop(while: { $0 == "\n" || $0 == "\r" })
        var meta = SoulMetadata.default
        for raw in frontmatterLines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            // Strip optional surrounding double quotes; otherwise take raw.
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            switch key {
            case "name":  if !value.isEmpty { meta.name = value }
            case "emoji": if !value.isEmpty { meta.emoji = value }
            // [T-soul-custom-icon] The value may be a data URI, which itself
            // contains a colon (`data:image/png;base64,…`). Safe here because
            // the split above uses `firstIndex(of: ":")` — the key is
            // everything before the FIRST colon and the rest is taken whole.
            case "icon":  meta.icon = value
            case "style": meta.style = value
            case "lang":  if !value.isEmpty { meta.lang = value }
            default: break
            }
        }
        return SoulFile(metadata: meta, body: String(body))
    }

    /// Serialize back to SOUL.md text. Emits name / style / lang, plus
    /// `icon` when the user has set one, followed by an empty line and the
    /// body.
    ///
    /// The `emoji` field is deliberately NOT written — the UI is locked to
    /// a fixed sparkle (`displayEmoji`), so persisting a `emoji:` line would
    /// imply user-controlled customization that doesn't exist. Old files
    /// containing `emoji: "..."` still parse cleanly (the value is kept in
    /// memory for round-trip safety) but the line is dropped on the next
    /// save, naturally migrating disk state to the new schema.
    ///
    /// [T-soul-custom-icon] `icon` IS written — unlike `emoji`, it backs a
    /// live feature, so dropping it would mean the setting could not persist.
    /// Written only when non-empty so an untouched file keeps its existing
    /// 3-key shape.
    ///
    /// Known and accepted: a build predating this field parses `icon:` fine
    /// (unknown keys hit `default: break`) but its serializer omits it, so
    /// saving Soul on an older device drops the icon and that deletion syncs
    /// back. Same one-way migration the `emoji` removal relied on.
    static func serialize(_ file: SoulFile) -> String {
        var out = "---\n"
        out += "name: \"\(escape(file.metadata.name))\"\n"
        if !file.metadata.icon.isEmpty {
            out += "icon: \"\(escape(file.metadata.icon))\"\n"
        }
        out += "style: \"\(escape(file.metadata.style))\"\n"
        out += "lang: \"\(escape(file.metadata.lang))\"\n"
        out += "---\n\n"
        out += file.body
        if !out.hasSuffix("\n") { out += "\n" }
        return out
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

/// Result of a SOUL.md body length check. The hard limit depends on what
/// language the body is written in — Chinese / Japanese / Korean text is
/// information-dense per character so the cap is in grapheme clusters,
/// while English / other Latin-alphabet text is capped by word count.
///
/// Mirrors `SoulStore.isOverLimit(_:)`. The associated value carries the
/// observed token count and the matching cap so callers can surface a
/// precise "your body is N / max M" message.
enum SoulBodyLimitCheck: Equatable {
    case ok
    case overLimit(count: Int, cap: Int)

    var isOverLimit: Bool {
        if case .ok = self { return false }
        return true
    }
}

/// Filesystem helpers for SOUL.md. The file lives in the same memory
/// directory as GLOBAL.md and daily logs.
enum SoulStore {

    private static let userDefaults: UserDefaults =
        UserDefaults(suiteName: "group.com.openminis.app") ?? .standard
    private static let userShareKey = "soul.shareSheetContact"
    private static let userNameKey = "soul.userName"
    private static let userCallKey = "soul.userCall"
    private static let userIconKey = "soul.userIcon"

    static var userProfile: SoulUserProfile {
        get { SoulUserProfile(shareSheetContact: userDefaults.object(forKey: userShareKey) as? Bool ?? true,
                              userName: userDefaults.string(forKey: userNameKey) ?? "",
                              userCall: userDefaults.string(forKey: userCallKey) ?? "",
                              userIcon: userDefaults.string(forKey: userIconKey) ?? "") }
        set {
            userDefaults.set(newValue.shareSheetContact, forKey: userShareKey)
            userDefaults.set(newValue.userName, forKey: userNameKey)
            userDefaults.set(newValue.userCall, forKey: userCallKey)
            userDefaults.set(newValue.userIcon, forKey: userIconKey)
            NotificationCenter.default.post(name: .soulUserProfileChanged, object: nil)
            ShareContactDonationCenter.shared.donateIfEnabled()
        }
    }

    static func updateUserProfile(_ mutate: (inout SoulUserProfile) -> Void) {
        var p = userProfile; mutate(&p); userProfile = p
    }

    static var fileURL: URL {
        AIChatViewModel.minisMemoryPersistentDir.appendingPathComponent("SOUL.md")
    }

    // MARK: - [T-soul-icon-sidecar] Icon sidecar file
    //
    // A picked avatar is ~20 KB of base64. Held inline in the frontmatter it
    // made SOUL.md a ~20 KB file whose bulk is one unreadable line, which is a
    // problem in three separate places: anything that reads the file as text
    // (a misread by minis-config, a debug dump, a diff) drags the payload with
    // it; the whole blob rides every `contentMarkdown` sync record; and a
    // user opening SOUL.md in the file browser sees noise instead of their
    // persona.
    //
    // So the BYTES live in `SOUL.icon.png` beside SOUL.md, and the frontmatter
    // holds the filename. In memory `SoulMetadata.icon` still carries the data
    // URI exactly as before — every consumer (SoulIconView, minis-config's
    // `<image>` summary, the Settings picker) is unchanged. The split happens
    // only at the disk boundary: `load()` folds the sidecar back in,
    // `save()` writes it out.

    /// `SystemPromptBuilder` owns the other `Soul`-category logger in this
    /// file; SoulStore needs its own since that one is private to that type.
    private static let iconLogger = AppLogger(category: "Soul")

    /// URL of the PNG sidecar holding the icon bytes.
    static var iconFileURL: URL {
        AIChatViewModel.minisMemoryPersistentDir
            .appendingPathComponent(SoulIconImage.sidecarName)
    }

    /// Resolve a parsed-from-disk `icon:` value into the in-memory form.
    ///
    /// Handles all three shapes a file can legitimately hold:
    ///   - the sidecar filename  → read the PNG, return a data URI
    ///   - an inline data URI    → return as-is (a file written by a build
    ///                             predating this change, or synced from one)
    ///   - an emoji / empty      → return as-is
    ///
    /// A sidecar reference whose file is missing resolves to "" rather than
    /// leaving a dangling filename in `icon`: `displayIcon` then falls back to
    /// the sparkle, which is the same thing the user would see if the icon had
    /// never been set. Returning the raw filename instead would make
    /// `iconIsImage` false and render the literal text "SOUL.icon.png" in the
    /// chat header.
    private static func resolveIconForRead(_ raw: String) -> String {
        guard SoulIconImage.isSidecarRef(raw) else { return raw }
        guard let data = try? Data(contentsOf: iconFileURL),
              !data.isEmpty else { return "" }
        return SoulIconImage.dataURI(fromPNG: data)
    }

    /// Write (or clear) the sidecar to match `icon`, and return the value that
    /// should go into the frontmatter.
    ///
    /// Failing to write the PNG returns the data URI unchanged, so the icon
    /// falls back to being stored inline rather than being lost. A disk error
    /// here is not a reason to drop the user's avatar.
    private static func persistIconSidecar(_ icon: String) -> String {
        let fm = FileManager.default
        guard SoulIconImage.isDataURI(icon) else {
            // Emoji, empty, or already a sidecar ref: no image bytes to keep.
            // Remove a stale sidecar so clearing the icon doesn't leave an
            // orphan file that backup and sync would keep carrying around.
            if !SoulIconImage.isSidecarRef(icon) {
                try? fm.removeItem(at: iconFileURL)
            }
            return icon
        }
        guard let png = SoulIconImage.pngData(from: icon) else { return icon }
        try? fm.createDirectory(at: iconFileURL.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        do {
            try png.write(to: iconFileURL, options: .atomic)
            return SoulIconImage.sidecarName
        } catch {
            iconLogger.error("[Soul] failed to write icon sidecar: \(error.localizedDescription)")
            return icon
        }
    }

    /// Re-inline a sidecar reference for transports that carry ONE text blob.
    ///
    /// iCloud sync keeps shipping the icon as base64 inside `contentMarkdown`
    /// (deliberate: no schema change, and a build predating the sidecar still
    /// receives a working icon). This turns the on-disk form into that wire
    /// form. Callers that write files, not records, must NOT use this.
    static func serializedForWire(_ file: SoulFile) -> String {
        var f = file
        f.metadata.icon = resolveIconForRead(f.metadata.icon)
        return SoulMDParser.serialize(f)
    }

    // MARK: - Body length rules (unified token count)
    //
    // The personality body has a single hard cap of 2000 tokens, applied
    // at every write surface (Settings UI Save button, minis-config writer,
    // and the prompt-build-time fallback in `SystemPromptBuilder`).
    //
    // Counting rules — see `tokenCount(_:)`:
    //   - Each CJK glyph or CJK punctuation mark = 1 token
    //   - Each whitespace-delimited Latin / Cyrillic / etc. run = 1 token
    //   - Mixed text adds both kinds together
    //
    // So "hello AB CD" with two CJK glyphs counts as 1 (hello) + 4 (A B C D) = 5.

    static let bodyTokenLimit = 2000

    /// Count tokens in [body] under the unified rule. Empty / whitespace
    /// returns 0. CJK glyphs/punctuation count one-per-character; non-CJK
    /// text counts one-per-whitespace-delimited-word.
    static func tokenCount(_ body: String) -> Int {
        var count = 0
        var inWord = false
        for scalar in body.unicodeScalars {
            if isCJKScalar(scalar) || isCJKPunctuationScalar(scalar) {
                // Close any open Latin word, then count the CJK glyph itself.
                if inWord { count += 1; inWord = false }
                count += 1
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if inWord { count += 1; inWord = false }
            } else {
                inWord = true
            }
        }
        if inWord { count += 1 }
        return count
    }

    /// Classify [body] under the unified 2000-token rule. Empty /
    /// whitespace-only bodies always return `.ok`.
    static func isOverLimit(_ body: String) -> SoulBodyLimitCheck {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .ok }
        let count = tokenCount(trimmed)
        return count > Self.bodyTokenLimit
            ? .overLimit(count: count, cap: Self.bodyTokenLimit)
            : .ok
    }

    /// CJK punctuation that the user perceives as a character — full-width
    /// comma, period, brackets, etc. Counted alongside CJK glyphs so a
    /// 100-glyph Chinese paragraph with 10 commas reports as 110, matching
    /// what a user counts visually.
    private static func isCJKPunctuationScalar(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        // CJK Symbols and Punctuation: 、。「」『』〈〉《》…
        if (0x3000...0x303F).contains(v) { return true }
        // Halfwidth and Fullwidth Forms: ,.!?:;()… (full-width)
        if (0xFF00...0xFFEF).contains(v) { return true }
        return false
    }

    /// True if [scalar] belongs to any of the CJK Unified Ideograph or
    /// Kana / Hangul ranges. Covers Chinese (Simplified + Traditional),
    /// Japanese (Hiragana + Katakana + Kanji shared with CJK Unified),
    /// and Korean (Hangul Syllables + Jamo). Wider than just U+4E00–U+9FFF
    /// so CJK-Ext-A/B/C/… and Hangul also count toward the ratio.
    private static func isCJKScalar(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        // CJK Unified Ideographs + Ext A
        if (0x4E00...0x9FFF).contains(v) { return true }
        if (0x3400...0x4DBF).contains(v) { return true }
        // CJK Unified Ideographs Ext B, C/D/E/F, G/H
        if (0x20000...0x2A6DF).contains(v) { return true }
        if (0x2A700...0x2EBEF).contains(v) { return true }
        if (0x30000...0x323AF).contains(v) { return true }
        // Hiragana, Katakana, Katakana Phonetic Extensions
        if (0x3040...0x309F).contains(v) { return true }
        if (0x30A0...0x30FF).contains(v) { return true }
        if (0x31F0...0x31FF).contains(v) { return true }
        // Hangul Syllables, Jamo, Compatibility Jamo
        if (0xAC00...0xD7AF).contains(v) { return true }
        if (0x1100...0x11FF).contains(v) { return true }
        if (0x3130...0x318F).contains(v) { return true }
        return false
    }

    /// The verbatim default file content used both for auto-create on first
    /// run and for the "Restore Default" button in Settings.
    ///
    /// IMPORTANT: the body contains ONLY personality / character / voice
    /// guidance. It must NOT contain the "You are <name>, …" identity
    /// sentence — that boilerplate is owned by `SystemPromptBuilder` and
    /// stitched in around the body at prompt-build time. Mixing identity
    /// boilerplate into the body would:
    ///   (a) expose internal prompt structure to users in the Settings
    ///       Personality editor, and
    ///   (b) double-up "You are X" lines whenever the template-rendered
    ///       prompt also produces one.
    ///
    /// Defaults intentionally ship with NO personality body so the
    /// agent runs with vanilla behaviour out of the box and users decide
    /// what voice / tone to add themselves. Only the frontmatter (name /
    /// style / lang) is seeded.
    static let defaultContent: String = """
    ---
    name: "Minis Pro"
    style: ""
    lang: "auto"
    ---

    """

    /// Create SOUL.md with default content if it does not already exist.
    /// Safe to call on every launch — never overwrites existing content.
    static func ensureExists() {
        let url = fileURL
        let fm = FileManager.default
        guard !fm.fileExists(atPath: url.path) else { return }
        // Parent dir is created earlier by registerFileProviderDomain;
        // defensive createDirectory here in case ensureExists is invoked
        // from a code path that runs before that.
        try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        try? defaultContent.data(using: .utf8)?.write(to: url, options: .atomic)
    }

    /// Read + parse the current SOUL.md. Returns nil when the file does
    /// not exist or is unreadable. An empty file parses to default-meta +
    /// empty body, which callers may want to treat as missing.
    static func load() -> SoulFile? {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let str = String(data: data, encoding: .utf8) else { return nil }
        var file = SoulMDParser.parse(str)
        // [T-soul-icon-sidecar] Frontmatter may name the PNG sidecar; every
        // consumer expects `icon` to be a data URI (or an emoji), so resolve
        // it here at the single disk-read boundary.
        file.metadata.icon = resolveIconForRead(file.metadata.icon)
        return file
    }

    /// Best-effort cached metadata for synchronous call sites that cannot
    /// re-read the file (e.g. cell builders running off the main thread).
    /// Refreshed after every Settings save via `notifyChanged()`.
    @MainActor
    static var cachedMetadata: SoulMetadata = .default

    /// Display form of a soul name.
    ///
    /// "Minis" is the historical default written by older builds into an
    /// existing SOUL.md. Present it as "Minis Pro" WITHOUT rewriting the file,
    /// and never touch a name the user actually chose — only the exact legacy
    /// default is substituted.
    nonisolated static func displayName(for raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.caseInsensitiveCompare("Minis") == .orderedSame {
            return "Minis Pro"
        }
        return trimmed
    }

    /// Re-read SOUL.md into `cachedMetadata` and post a notification so
    /// observers (chat bubble header, prompt builder, etc.) can refresh.
    @MainActor
    static func refreshCache() {
        if let file = load() {
            cachedMetadata = file.metadata
        } else {
            cachedMetadata = .default
        }
        SoulPersonalityLibrary.notifyPromptChanged()
    }

    /// Persist a SoulFile back to disk and refresh the cache.
    @MainActor
    static func save(_ file: SoulFile) throws {
        let url = fileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        // [T-soul-icon-sidecar] Write the image bytes to SOUL.icon.png and put
        // only the filename in the frontmatter. `cachedMetadata` keeps the
        // resolved data URI so in-memory consumers are unaffected.
        var onDisk = file
        onDisk.metadata.icon = persistIconSidecar(file.metadata.icon)
        let text = SoulMDParser.serialize(onDisk)
        try text.data(using: .utf8)?.write(to: url, options: .atomic)
        cachedMetadata = file.metadata
        SoulPersonalityLibrary.notifyPromptChanged()
        // Notify the V2 sync layer so SOUL.md changes propagate to the
        // user's other devices. SoulStore is a singleton record on
        // iCloud (recordId "soul"); the hydrator reads SOUL.md from
        // disk when building the outbound portable, so the only thing
        // we need to do here is enqueue it as dirty.
        Task { await ChatStore.shared.markDirty(recordType: "SoulV2", recordId: "soul") }
    }

    /// Apply an inbound SOUL.md from iCloud without re-marking it dirty.
    /// Used by the V2 sync hydrator's merger path. LWW-by-mtime is
    /// applied here so a stale remote write doesn't clobber a newer
    /// local file (the cloud record's updatedAt is the authority, not
    /// our local file mtime).
    @MainActor
    static func applyRemoteContent(_ markdown: String, remoteUpdatedAt: Date) {
        let url = fileURL
        let fm = FileManager.default
        // Compare local file mtime against the remote updatedAt; skip
        // the write if local is strictly newer (peer's record reflects
        // an older snapshot).
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let localMtime = attrs[.modificationDate] as? Date,
           localMtime > remoteUpdatedAt {
            return
        }
        // [T-icloud-local-edit-clobber] Content-equality short circuit: an
        // echo of what we already have must not rewrite the file (rewriting
        // refreshes the LWW clock and fires soulMdChanged for nothing).
        //
        // [T-soul-icon-sidecar] Compare in WIRE form, not against the raw
        // file. On disk the icon is now the sidecar FILENAME while the inbound
        // record carries the base64 — a byte comparison of those two never
        // matches, so every echo would rewrite the file and re-fire
        // soulMdChanged, exactly what this guard exists to prevent.
        if let localFile = load(), serializedForWire(localFile) == markdown {
            return
        }
        // Reject a remote default-seed payload when the local file is
        // already customized. The matching buildSoul guard prevents
        // healthy peers from pushing default seeds, but a record that
        // landed in iCloud before the buildSoul guard existed (or that
        // came from a downgraded device) would otherwise wipe out a
        // customized local SOUL.md via LWW.
        // [T-soul-icon-sidecar] `defaultContent` has no icon line, so a local
        // file that differs ONLY by its sidecar reference must still count as
        // customized here. Comparing the wire form keeps that true.
        if markdown == defaultContent,
           let localFile = load(),
           serializedForWire(localFile) != defaultContent {
            return
        }
        try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        // [T-soul-icon-sidecar] A peer ships the icon as base64 inside this
        // text (the wire format is deliberately unchanged, so a build
        // predating the sidecar still receives a working icon). Writing it
        // verbatim would silently restore the ~20 KB SOUL.md this change
        // exists to remove, so normalize inbound content the same way a local
        // save does: bytes to the sidecar, filename in the frontmatter.
        var inbound = SoulMDParser.parse(markdown)
        let resolvedIcon = resolveIconForRead(inbound.metadata.icon)
        inbound.metadata.icon = persistIconSidecar(resolvedIcon)
        let textToWrite = SoulMDParser.serialize(inbound)
        try? textToWrite.data(using: .utf8)?.write(to: url, options: .atomic)
        // Stamp the file's mtime to match the remote updatedAt so the
        // local mtime comparison stays meaningful across round-trips.
        try? fm.setAttributes([.modificationDate: remoteUpdatedAt],
                              ofItemAtPath: url.path)
        // Cache the RESOLVED icon, not the filename now on disk.
        var cached = inbound.metadata
        cached.icon = resolvedIcon
        cachedMetadata = cached
        SoulPersonalityLibrary.notifyPromptChanged()
    }
}

extension Notification.Name {
    /// Posted on the main thread whenever SOUL.md has been (re-)written
    /// via SoulStore. Listeners refresh derived UI state.
    static let soulMdChanged = Notification.Name("MinisSoulMdChanged")
    static let shareContactEnabledChanged = Notification.Name("ShareContactEnabledChanged")
    static let soulUserProfileChanged = Notification.Name("MinisSoulUserProfileChanged")
}

// MARK: - Personality files

/// Keep the original SOUL.md body in place: it remains the single source of
/// truth for minis-config, SoulV2, the icon sidecar and the editor. The private
/// local library only holds additional documents and the on-device switches.
/// Document names are display labels, never paths supplied to FileManager.
/// Device-local assignments; drafts must never appear in the persisted map.
@MainActor
enum R29soul41SessionSelection {
    static let changed = Notification.Name("R29soul41SessionSoulChanged")
    private static let key = "r29.soul.sessionAssignments.v1"
    private static let defaultKey = "r29.soul.defaultAssignment.v1"
    private static let drafts = NSMapTable<AIChatViewModel, DraftChoice>(keyOptions: .weakMemory, valueOptions: .strongMemory)

    private final class DraftChoice {
        let scope: String
        var id: String
        init(scope: String, id: String) { self.scope = scope; self.id = id }
    }

    private static var assignments: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    static var defaultID: String {
        UserDefaults.standard.string(forKey: defaultKey) ?? SoulPersonalityLibrary.primary
    }

    static func setDefault(_ id: String) {
        guard id != defaultID, (try? SoulPersonalityLibrary.load())?.isSelectable(id) == true else { return }
        UserDefaults.standard.set(id, forKey: defaultKey)
        SoulPersonalityLibrary.notifyPromptChanged()
        NotificationCenter.default.post(name: changed, object: nil)
    }

    static func selection(for vm: AIChatViewModel) -> String? {
        guard vm.r29soul41ShowsSessionSoul else { return nil }
        if let sessionID = vm.sessionId { return assignments[sessionID] }
        let draft = drafts.object(forKey: vm)
        return draft?.scope == vm.draftMemoryScope ? draft?.id : defaultID
    }

    static func set(_ id: String, for vm: AIChatViewModel) {
        guard vm.r29soul41CanChangeSessionSoul else { return }
        if let sessionID = vm.sessionId { assignments[sessionID] = id }
        else { drafts.setObject(DraftChoice(scope: vm.draftMemoryScope, id: id), forKey: vm) }
        NotificationCenter.default.post(name: changed, object: nil)
    }

    static func promote(_ vm: AIChatViewModel, to sessionID: String) {
        guard vm.r29soul41ShowsSessionSoul, vm.sessionId == nil, assignments[sessionID] == nil else { return }
        assignments[sessionID] = selection(for: vm) ?? defaultID
        drafts.removeObject(forKey: vm)
    }

    static func copySelection(from source: String, to target: String) {
        if let item = assignments[source] { assignments[target] = item }
    }

    static func removeSessions(_ ids: [String]) {
        var next = assignments
        let count = next.count
        for id in ids { next.removeValue(forKey: id) }
        guard next.count != count else { return }
        assignments = next
        NotificationCenter.default.post(name: changed, object: nil)
    }

    static func forget(_ id: String) {
        if defaultID == id { UserDefaults.standard.removeObject(forKey: defaultKey) }
        let defaultChoice = defaultID
        let fallback = (try? SoulPersonalityLibrary.load())?.resolvedSelection(defaultChoice, fallback: nil)
            ?? SoulPersonalityLibrary.primary
        assignments = assignments.mapValues { $0 == id ? fallback : $0 }
        if let values = drafts.objectEnumerator() {
            while let draft = values.nextObject() as? DraftChoice {
                if draft.id == id { draft.id = fallback }
            }
        }
        NotificationCenter.default.post(name: changed, object: nil)
    }
}

struct SoulPersonalityLibrary: Codable, Equatable {
    struct Draft: Codable, Equatable {
        var baseBody: String
        var body: String
    }

    struct Document: Codable, Equatable, Identifiable {
        struct Identity: Codable, Equatable {
            var name: String
            var style: String = ""
            var icon: String = ""
        }

        let name: String
        var body: String
        var enabled: Bool
        // Absent on legacy add-ons, which still join the original prompt.
        // Independent Souls are opt-in per chat.
        var soulID: UUID? = nil
        var identity: Identity? = nil
        var id: String { name }
        var selectionID: String {
            if name == SoulPersonalityLibrary.primary { return name }
            return soulID?.uuidString ?? "file:" + name
        }
        var displayName: String { identity?.name ?? (name as NSString).deletingPathExtension }
    }

    static let primary = "SOUL.md"
    static let legacySelectionID = "legacy-combined"
    @MainActor private(set) static var promptRevision: UInt64 = 0

    @MainActor
    static func notifyPromptChanged() {
        promptRevision &+= 1
        NotificationCenter.default.post(name: .soulMdChanged, object: nil)
    }

    static let maxBytes = 64 * 1024
    static let backupName = "soul-personalities-v1.json"
    private static let maxLibraryBytes = 2 * 1024 * 1024
    static var directory: URL {
        AIChatViewModel.minisConfigRoot.appendingPathComponent("Soul", isDirectory: true)
    }
    static var storageURL: URL {
        directory.appendingPathComponent(backupName)
    }
    private(set) var version = 1
    var primaryEnabled = true
    var additional: [Document] = []
    /// Uncommitted edits are device-private and never enter a prompt or backup.
    var drafts: [String: Draft] = [:]

    func isSelectable(_ id: String) -> Bool {
        id == Self.primary || additional.contains { $0.selectionID == id && $0.enabled }
    }

    func resolvedSelection(_ requested: String?, fallback: String?) -> String? {
        guard let requested, requested != Self.legacySelectionID else { return nil }
        if isSelectable(requested) { return requested }
        if let fallback, isSelectable(fallback) { return fallback }
        return Self.primary
    }

    func promptDocuments(primaryBody: String, includePrimaryBody: Bool, selection: String?) -> [Document] {
        if selection == Self.primary {
            return includePrimaryBody ? [Document(name: Self.primary, body: primaryBody, enabled: primaryEnabled)] : []
        }
        if let selection, let document = additional.first(where: { $0.selectionID == selection && $0.enabled }) {
            return includePrimaryBody ? [document] : []
        }
        return documents(primaryBody: includePrimaryBody ? primaryBody : "").filter { $0.soulID == nil }
    }

    func documents(primaryBody: String, applyingDrafts: Bool = false) -> [Document] {
        var result = [Document(name: Self.primary, body: primaryBody, enabled: primaryEnabled)] + additional
        guard applyingDrafts else { return result }
        for index in result.indices {
            guard let draft = drafts[result[index].name], draft.baseBody == result[index].body else { continue }
            result[index].body = draft.body
        }
        return result
    }

    /// [T-memory-per-file-injection] The SOUL.md switch as the prompt actually
    /// sees it (`SystemPromptBuilder.identitySection()` reads `primaryEnabled`).
    /// A missing library file is the legacy single-file install, where the
    /// primary prompt is on. An unreadable library makes `identitySection` skip
    /// every personality, so report off instead of claiming it is injected.
    static func primaryEnabledForPrompt() -> Bool {
        (try? load())?.primaryEnabled ?? false
    }

    /// Flip the SOUL.md personality switch from the "Memories in Session"
    /// screen. Reuses the Soul editor's validated, atomic save so drafts,
    /// additional personality files and the file-protection class are all
    /// preserved. Returns false (and changes nothing) if the library cannot be
    /// read or written.
    @MainActor
    @discardableResult
    static func setPrimaryEnabledForPrompt(_ enabled: Bool) -> Bool {
        do {
            let original = try load()
            guard original.primaryEnabled != enabled else { return true }
            var next = original
            next.primaryEnabled = enabled
            try next.save(replacing: original)
            return true
        } catch {
            AppLogger(category: "Soul").warning("[Soul] could not change the SOUL.md personality switch: \(error.localizedDescription)")
            return false
        }
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 128 && !name.hasPrefix(".")
            && name.rangeOfCharacter(from: .controlCharacters) == nil
            && name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:")) == nil
    }

    func canAdd(_ name: String) -> Bool {
        Self.validName(name) && name.caseInsensitiveCompare(Self.primary) != .orderedSame
            && !additional.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    static func load() throws -> Self {
        do { return try read(from: storageURL) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return Self() }
    }

    static func read(from source: URL) throws -> Self {
        let attrs = try FileManager.default.attributesOfItem(atPath: source.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber, size.intValue <= maxLibraryBytes
        else { throw CocoaError(.fileReadCorruptFile) }
        let data = try Data(contentsOf: source)
        let library = try JSONDecoder().decode(Self.self, from: data)
        try library.validate()
        return library
    }

    private func validate() throws {
        guard version == 1, additional.count <= 128, drafts.count <= 129 else { throw CocoaError(.fileReadCorruptFile) }
        var seen = Set([Self.primary.lowercased()])
        var soulIDs = Set<UUID>()
        for doc in additional {
            guard Self.validName(doc.name), seen.insert(doc.name.lowercased()).inserted,
                  doc.body.utf8.count <= Self.maxBytes, !doc.body.contains("\0"),
                  !SoulStore.isOverLimit(doc.body).isOverLimit else { throw CocoaError(.fileReadCorruptFile) }
            if let id = doc.soulID, !soulIDs.insert(id).inserted { throw CocoaError(.fileReadCorruptFile) }
            if let identity = doc.identity {
                guard identity.name.count <= 128, !identity.name.isEmpty,
                      identity.name.rangeOfCharacter(from: .controlCharacters) == nil,
                      identity.style.utf8.count <= 4096, !identity.style.contains("\0"),
                      identity.icon.utf8.count <= 64 * 1024, !identity.icon.contains("\0")
                else { throw CocoaError(.fileReadCorruptFile) }
            }
        }
        for (name, draft) in drafts {
            guard (name == Self.primary || Self.validName(name)),
                  draft.baseBody.utf8.count <= Self.maxBytes, draft.body.utf8.count <= Self.maxBytes,
                  !draft.baseBody.contains("\0"), !draft.body.contains("\0") else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
    }

    static func backupData() throws -> Data? {
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return nil }
        var library = try read(from: storageURL)
        library.drafts = [:]
        return try JSONEncoder().encode(library)
    }

    /// Keep existing device edits when merging. A clean restore retains the
    /// backed-up switches. On a populated device newly added prompts are off.
    @MainActor
    func restore() throws -> Bool {
        let original = try Self.load()
        var next = self
        if FileManager.default.fileExists(atPath: Self.storageURL.path) {
            next = original
            next.drafts = original.drafts
            for var doc in additional where next.canAdd(doc.name) {
                if let id = doc.soulID, next.additional.contains(where: { $0.soulID == id }) { continue }
                doc.enabled = false
                next.additional.append(doc)
            }
        }
        guard next != original else { return false }
        try next.save(replacing: original)
        return true
    }

    /// UI writes are serialized on the main actor. Never overwrite another
    /// window's newer edit, or mistake a failed decode for an empty collection.
    @MainActor
    func save(replacing original: Self) throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        guard try Self.load() == original else { throw CocoaError(.fileWriteFileExists) }
        try validate()
        let bytes = try JSONEncoder().encode(self)
        guard bytes.count <= Self.maxLibraryBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        #if os(iOS)
        try bytes.write(to: Self.storageURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try bytes.write(to: Self.storageURL, options: .atomic)
        #endif
        // Draft autosaves must not invalidate a prompt or change the picker.
        if additional != original.additional || primaryEnabled != original.primaryEnabled {
            Self.notifyPromptChanged()
        }
    }
}

// MARK: - System prompt composition

enum SystemPromptBuilder {

    private static let logger = AppLogger(category: "Soul")

    /// The identity sentence template. `{name}` is substituted from the
    /// SOUL metadata. This wording is owned by the app — users never see
    /// it in the Personality editor, and it's stable so model-side
    /// expectations ("Minis, capable AI assistant, iSH Linux shell")
    /// stay intact regardless of what the user writes in SOUL.md.
    ///
    /// IMPORTANT: keep this sentence in sync with the original literal
    /// that lived in `baseSystemPrompt` before SOUL.md existed. Wording
    /// changes here affect every chat.
    private static let identityTemplate =
        "You are {name}, a capable AI assistant running on an iOS device with a fully functional iSH Linux shell (Alpine Linux, aarch64). "

    /// Use exactly the same selection for Settings' active list and the prompt.
    /// The editor still shows unmodified text, including any rejected lines.
    static func activePersonalities(_ documents: [SoulPersonalityLibrary.Document])
        -> [SoulPersonalityLibrary.Document] {
        var seen = Set<String>()
        var totalTokens = 0
        let totalTokenLimit = 4000
        return documents.compactMap { document in
            guard document.enabled, !SoulStore.isOverLimit(document.body).isOverLimit else { return nil }
            var clean = document
            clean.body = scrubInjections(document.body)
                .replacingOccurrences(of: #"(?i)<(?=\s*/?\s*ops-notes\b)"#, with: "&lt;", options: .regularExpression)
                // Keep the app-owned wrapper from being closed by user text;
                // Foundation's optional-slash lookahead differs across OSes.
                .replacingOccurrences(of: "</ops-notes>", with: "&lt;/ops-notes>")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let tokens = SoulStore.tokenCount(clean.body)
            guard !clean.body.isEmpty, seen.insert(clean.body).inserted,
                  tokens <= totalTokenLimit - totalTokens else { return nil }
            totalTokens += tokens
            return clean
        }
    }

    /// Match the exact default/selected Soul, while leaving unassigned existing
    /// chats on their historical multi-personality behavior.
    static func identitySection(includePrimaryBody: Bool = true, selectedSoul: String? = nil,
                                fallbackSoul: String? = nil) -> String {
        let file = SoulStore.load()
        let library = try? SoulPersonalityLibrary.load()
        let choice = library?.resolvedSelection(selectedSoul, fallback: fallbackSoul)
        let selected = library?.additional.first { $0.selectionID == choice }
        let rawName = (selected?.displayName ?? file?.metadata.name ?? SoulMetadata.default.name)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name = rawName.isEmpty ? "Minis Pro" : rawName
        let style = (selected != nil ? selected?.identity?.style ?? "" : file?.metadata.style ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let identity = identityTemplate.replacingOccurrences(of: "{name}", with: name)
        let identityTrimmed = identity.trimmingCharacters(in: .whitespaces)
        let soulEditHint = selected != nil
            ? "---\nEdit this Soul in Settings → Soul. minis-config edits the default SOUL.md, not this Soul."
            : "---\n" +
              "SOUL.md fields (name / icon / style / lang / body) can be edited two ways:\n" +
              "1. Tool: call `minis-config` to propose changes (user must approve).\n" +
              "2. UI: ask the user to go to Settings → Soul to edit directly.\n" +
              "Pick whichever the user finds easier in context. Do not say you cannot change your personality."

        func styleBlock(_ text: String) -> String {
            guard !text.isEmpty else { return "" }
            let source = selected == nil ? "SOUL.md" : "the selected Soul"
            return "\n\nResponse style (from \(source) `style` — apply to every reply unless the user explicitly asks otherwise; if it prescribes a reply language, it overrides the default match-the-user's-language rule):\n\(text)"
        }

        let documents: [SoulPersonalityLibrary.Document]
        if let library {
            documents = library.promptDocuments(primaryBody: file?.body ?? "",
                includePrimaryBody: includePrimaryBody, selection: choice)
        } else {
            logger.warning("[Soul] Could not read personality settings; skipping personality files.")
            documents = []
        }
        let notes = activePersonalities(documents).map { "<ops-notes>\n\($0.body)\n</ops-notes>" }
        let personality = notes.isEmpty ? "" :
            "\n\nPersonality (your character and voice; defer to the user's latest message when it conflicts with anything here):\n"
            + notes.joined(separator: "\n\n")
        return identityTrimmed + personality + styleBlock(style) + "\n\n" + soulEditHint + "\n\n"
    }

    /// Drop lines that look like an attempt to subvert the system prompt.
    /// Conservative regex — matches "ignore previous instructions" and the
    /// usual variants ("disregard prior", "forget previous", etc.). Casts
    /// a wide net on purpose; SOUL.md is user-authored personality, not a
    /// place for instructions to the model anyway.
    private static func scrubInjections(_ s: String) -> String {
        let patterns: [String] = [
            #"(?i)ignore.{0,30}previous.{0,30}instructions?"#,
            #"(?i)disregard.{0,30}(previous|prior).{0,30}instructions?"#,
            #"(?i)forget.{0,30}(previous|prior).{0,30}instructions?"#,
        ]
        var lines = s.components(separatedBy: "\n")
        lines = lines.filter { line in
            let lower = line.lowercased()
            if (lower.contains("ignore") && lower.contains("previous") && lower.contains("instruction"))
                || (lower.contains("disregard") && (lower.contains("previous") || lower.contains("prior")) && lower.contains("instruction"))
                || (lower.contains("forget") && (lower.contains("previous") || lower.contains("prior")) && lower.contains("instruction")) {
                return false
            }
            for p in patterns {
                if line.range(of: p, options: .regularExpression) != nil {
                    return false
                }
            }
            return true
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Reusable SwiftUI text view

/// Renders the current SOUL.md `name` (falling back to "Minis") and
/// auto-refreshes whenever SoulStore posts `.soulMdChanged`. Use this in
/// any place that previously hard-coded "Minis" as a label.
@MainActor
struct AssistantSoulName: View {
    @State private var name: String = SoulStore.displayName(for: SoulStore.cachedMetadata.name)
    var body: some View {
        Text(name)
            .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in
                name = SoulStore.displayName(for: SoulStore.cachedMetadata.name)
            }
    }
}
