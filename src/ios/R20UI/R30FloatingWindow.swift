import SwiftUI
import WebKit
import AVFoundation
import Combine

enum R30WindowRules {
    static let preferenceKey = "appearance.chatFloatingWindows"
    static let capacity = 3
    static let threshold: CGFloat = 64

    static func allows(_ handle: SessionHandle, enabled: Bool, restricted: Bool) -> Bool {
        enabled && !restricted && !handle.isEphemeral && !handle.id.isEmpty && !handle.id.hasPrefix("draft:")
    }

    static func pull(_ offset: CGSize) -> CGFloat {
        offset.height > abs(offset.width) ? offset.height : 0
    }

    /// Keep normalized vertical position across rotations and keyboard size changes.
    static func bounds(size: CGSize, bubble: CGSize, top: CGFloat, bottom: CGFloat) -> CGRect? {
        let x = bubble.width / 2 + 10
        let y = bubble.height / 2 + 10
        let width = size.width - 2 * x
        let height = size.height - 2 * y - top - bottom
        guard width >= 0, height >= 0 else { return nil }
        return CGRect(x: x, y: y + top, width: width, height: height)
    }

    static func clamp(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        CGPoint(x: min(max(point.x, bounds.minX), bounds.maxX),
                y: min(max(point.y, bounds.minY), bounds.maxY))
    }
}

enum R30WindowSource {
    case image(URL), gallery(GalleryPresentation), web(URL, local: Bool), video(URL), audio(URL)

    var sheet: Bool {
        switch self { case .web, .audio: return true; default: return false }
    }

    var icon: String {
        switch self {
        case .web: return "globe"
        case .image, .gallery: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        }
    }
}

/// Only the parked preview survives dismissal, in memory. No persistent URL,
/// screenshot or shared image cache entry is created by minimizing a preview.
@MainActor final class R30WindowItem: ObservableObject, Identifiable {
    let id = UUID()
    let owner: SessionHandle
    let source: R30WindowSource
    var web: WebViewHolder?
    var video: AVPlayer?
    var audio: GlobalAudioPlayer?
    var page = 0
    var minimized = false
    var started = false
    var trailing = true
    var fraction: CGFloat = 0.72
    @Published var thumbnail: UIImage?
    @Published var pending = false
    @Published private(set) var closed = false

    init(owner: SessionHandle, source: R30WindowSource) {
        self.owner = owner
        self.source = source
        switch source {
        case .video(let url): video = AVPlayer(url: url)
        case .audio: audio = GlobalAudioPlayer.forPreview()
        case .web(let url, let local): web = WebViewHolder(url: url, localFile: local)
        case .gallery(let gallery): page = gallery.startIndex
        case .image: break
        }
    }

    func pause() {
        video?.pause()
        audio?.pauseForPreview()
        web?.webView.pauseAllMediaPlayback(completionHandler: nil)
    }

    func close() {
        guard !closed else { return }
        closed = true
        pause()
        video?.replaceCurrentItem(with: nil)
        audio?.stop()
        web?.webView.stopLoading()
        thumbnail = nil
    }

    func capture() {
        guard let web else { return }
        let options = WKSnapshotConfiguration()
        options.snapshotWidth = 300
        web.webView.takeSnapshot(with: options) { [weak self] image, _ in
            guard let self, self.minimized, !self.closed else { return }
            self.thumbnail = image
        }
    }
}

@MainActor final class R30WindowRegistry: ObservableObject {
    static let shared = R30WindowRegistry()
    @Published private(set) var windows: [R30WindowItem] = []
    private let presented = NSHashTable<R30WindowItem>.weakObjects()
    private var subscriptions: Set<AnyCancellable> = []
    weak var visible: AIChatViewModel?

    private init() {
        let center = NotificationCenter.default
        for name in [Notification.Name.r20SessionDidDelete, .r20EphemeralSessionDidPurge, .sessionsDeletedElsewhere] {
            center.publisher(for: name).receive(on: DispatchQueue.main).sink { [weak self] note in
                if let id = note.object as? String { self?.remove(sessionID: id) }
                for id in note.userInfo?["ids"] as? [String] ?? [] { self?.remove(sessionID: id) }
            }.store(in: &subscriptions)
        }
        SessionLockStore.shared.$lockedSessionIds.dropFirst().sink { [weak self] ids in
            guard let self else { return }
            for id in ids { self.remove(sessionID: id) }
        }.store(in: &subscriptions)
        SessionLockStore.shared.$appIsLocked.filter { $0 }.sink { [weak self] _ in
            self?.removeAll()
        }.store(in: &subscriptions)
        center.publisher(for: UIApplication.didReceiveMemoryWarningNotification).sink { [weak self] _ in
            self?.discard { _ in true }
        }.store(in: &subscriptions)
        center.publisher(for: UIApplication.willResignActiveNotification).sink { [weak self] _ in
            guard let self else { return }
            for item in self.windows + self.presented.allObjects { item.pause() }
        }.store(in: &subscriptions)
    }

    func observe(_ item: R30WindowItem) {
        presented.add(item)
        windows.forEach { $0.pause() }
    }

    func park(_ item: R30WindowItem) {
        discard { $0.owner.id == item.owner.id && $0 !== item }
        guard !windows.contains(where: { $0 === item }) else { return }
        item.minimized = true
        item.capture()
        if windows.count >= R30WindowRules.capacity { windows.removeFirst().close() }
        windows.append(item)
    }

    func restore(_ item: R30WindowItem) {
        windows.removeAll { $0 === item }
        item.minimized = false
        item.pending = false
    }

    private func discard(_ matches: (R30WindowItem) -> Bool) {
        let expired = windows.filter(matches)
        guard !expired.isEmpty else { return }
        windows.removeAll(where: matches)
        expired.forEach { $0.close() }
    }

    func remove(sessionID: String) {
        discard { $0.owner.id == sessionID }
        for item in presented.allObjects where item.owner.id == sessionID { item.close() }
    }

    func removeAll() {
        discard { _ in true }
        presented.allObjects.forEach { $0.close() }
    }
}
