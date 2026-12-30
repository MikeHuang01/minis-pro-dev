import Foundation

// R20 S09 · domain decisions and content-free diagnostics. The WebKit objects
// live in BrowserUseManager/BrowserTabPool; this Foundation-only file owns the
// rules so an ephemeral pool cannot fall back to an ordinary store or a shared
// download/env/history path just because a new action was added later.

enum BrowserPrivacyMode: Equatable, Sendable {
    case denied
    case ordinary(SessionHandle)
    case ephemeral(SessionHandle)

    var handle: SessionHandle? {
        switch self {
        case .ordinary(let h), .ephemeral(let h): return h
        case .denied: return nil
        }
    }

    var isEphemeral: Bool {
        if case .ephemeral = self { return true }
        return false
    }

    var isOrdinary: Bool {
        if case .ordinary = self { return true }
        return false
    }

    var denialReason: String? {
        guard let h = handle else { return "A session identity is required before the browser can open." }
        if h.isEphemeral { return "Private browsing is unavailable in this context." }
        return nil
    }
}

enum BrowserNativeIsolation: Equatable, Sendable {
    case unavailable
    case ordinaryDefault
    case ephemeralNonPersistent
}

enum BrowserPrivacyAction: String, Equatable, Sendable {
    case navigate, read, executeJS, getCookies, setCookies, screenshot, fetch, download
    case history, cookieBackup, urlRestore, diagnostics, sessionNotice, windowOpen, rebuild
}

enum BrowserPrivacyPolicy {
    static func mode(for handle: SessionHandle?) -> BrowserPrivacyMode {
        guard let handle else { return .denied }
        guard !handle.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .denied }
        return handle.isEphemeral ? .ephemeral(handle) : .ordinary(handle)
    }

    static func allows(_ mode: BrowserPrivacyMode, revoked: Bool, expired: Bool,
                       generationCurrent: Bool, nativeIsolation: BrowserNativeIsolation) -> Bool {
        guard !revoked, !expired, generationCurrent else { return false }
        switch mode {
        case .denied: return false
        case .ordinary: return nativeIsolation == .ordinaryDefault
        case .ephemeral: return nativeIsolation == .ephemeralNonPersistent
        }
    }

    /// Pure allow-list. Ephemeral mode fails closed for every action that has a
    /// durable sink outside its WKWebsiteDataStore. Download/env/history/log
    /// leaks are therefore denied at the browser boundary, not merely scrubbed
    /// after writing. Ordinary keeps its existing browser capabilities.
    static func allows(_ action: BrowserPrivacyAction, mode: BrowserPrivacyMode) -> Bool {
        switch mode {
        case .denied: return false
        case .ordinary: return true
        case .ephemeral:
            switch action {
            case .navigate, .read, .executeJS, .setCookies, .windowOpen, .rebuild: return true
            case .getCookies, .screenshot, .fetch, .download, .history, .cookieBackup,
                 .urlRestore, .diagnostics, .sessionNotice: return false
            }
        }
    }

    /// A private domain never reads or writes a recovery record. Ordinary
    /// records may keep their existing URL-based format for user-visible restore.
    static func canPersistOrRestoreURL(_ mode: BrowserPrivacyMode) -> Bool { mode.isOrdinary }
    static func canWriteDiagnostics(_ mode: BrowserPrivacyMode) -> Bool { !mode.isEphemeral && mode.handle != nil }
    static func canUseSharedCookieBackup(_ mode: BrowserPrivacyMode) -> Bool { mode.isOrdinary }
    static func canReturnURLToCaller(_ mode: BrowserPrivacyMode) -> Bool { mode.isOrdinary }
    static func canCreateScreenshotFile(_ mode: BrowserPrivacyMode) -> Bool { mode.isOrdinary }
    static func canPrint(_ mode: BrowserPrivacyMode) -> Bool { mode.isOrdinary }

    /// Existing private roots may be reopened only when both the user-facing
    /// row is confirmed private and the R20 lease is still attached.
    static func trusted(_ mode: BrowserPrivacyMode, leaseCurrent: Bool,
                        exactEphemeralRoot: Bool, ordinarySessionLoaded: Bool) -> Bool {
        guard let handle = mode.handle, leaseCurrent else { return false }
        if handle.isEphemeral { return exactEphemeralRoot }
        return ordinarySessionLoaded && !exactEphemeralRoot
    }
}

/// Logs must never be a second copy of the browsing history. This helper only
/// emits counts/sizes, never the URL, host, query, path, cookie name/value,
/// page title, user text, or raw error.localizedDescription.
enum BrowserLogSanitizer {
    static func urlBytes(_ value: String?) -> Int { value?.utf8.count ?? 0 }
    static func count(_ value: String?) -> Int { value?.count ?? 0 }
    static func error(_ error: Error) -> String {
        let ns = error as NSError
        // A domain is caller-supplied text. Even system domains are emitted as
        // fixed labels, and an unknown domain (which may itself be a URL or
        // page-controlled text) is never echoed. Only numeric codes survive.
        let label: String
        switch ns.domain {
        case NSCocoaErrorDomain: label = "cocoa"
        case NSPOSIXErrorDomain: label = "posix"
        case NSOSStatusErrorDomain: label = "osstatus"
        case NSURLErrorDomain: label = "url"
        default: label = "other"
        }
        return "domain=\(label) code=\(ns.code)"
    }
    static func isWebScheme(_ value: String?) -> Bool {
        guard let value else { return false }
        let lower = value.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }
}
