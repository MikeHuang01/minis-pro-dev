import Foundation
import Combine

/// Device-local explicit thumbnail choice. The global "Tool Preview Window"
/// setting still controls availability; this remembers whether the user opened
/// the current session's finished preview. Closing removes only this marker.
enum ToolPreviewPreferenceStore {
    static let keyPrefix = "session.toolPreviewOpen.v1."

    static func key(for sessionId: String) -> String { keyPrefix + sessionId }

    static func isOpen(_ sessionId: String, defaults: UserDefaults = .standard) -> Bool {
        guard !sessionId.isEmpty else { return false }
        return defaults.bool(forKey: key(for: sessionId))
    }

    static func write(_ open: Bool, sessionId: String, defaults: UserDefaults = .standard) {
        guard !sessionId.isEmpty else { return }
        if open {
            defaults.set(true, forKey: key(for: sessionId))
        } else {
            defaults.removeObject(forKey: key(for: sessionId))
        }
    }

    static func remove(sessionId: String, defaults: UserDefaults = .standard) {
        guard !sessionId.isEmpty else { return }
        defaults.removeObject(forKey: key(for: sessionId))
    }
}

/// Shared by the chat's floating bar and its individual tool rows. It never
/// starts, resumes, or replays a tool. With no explicit choice, only a live
/// step shows a thumbnail; an explicit open survives leaving the chat, cache
/// eviction, and relaunch until the user closes it or clears/deletes the chat.
/// Main-thread use mirrors the view model and its view state.
final class ToolPreviewVisibility: ObservableObject {
    @Published private(set) var isExplicitOpen = false
    private(set) var sessionId: String?
    private let defaults: UserDefaults
    private static let changed = Notification.Name("minis.toolPreviewVisibility.changed")
    private var observation: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        observation = NotificationCenter.default.addObserver(forName: Self.changed, object: defaults, queue: .main) { [weak self] event in
            guard let self, let id = event.userInfo?["id"] as? String, id == self.sessionId else { return }
            let value = ToolPreviewPreferenceStore.isOpen(id, defaults: self.defaults)
            if self.isExplicitOpen != value { self.isExplicitOpen = value }
        }
    }

    deinit { if let observation { NotificationCenter.default.removeObserver(observation) } }

    /// Called from the view model's session binding. A draft's explicit open
    /// choice moves to its newly created real ID. Existing sessions restore
    /// their own choice; A → B → A cannot carry A's state through B.
    func bind(sessionId newId: String?, previous: String?) {
        guard previous != newId else { return }
        guard let newId, !newId.isEmpty else {
            sessionId = nil
            if isExplicitOpen { isExplicitOpen = false }
            return
        }
        if previous == nil, isExplicitOpen {
            ToolPreviewPreferenceStore.write(true, sessionId: newId, defaults: defaults)
        } else {
            let restored = ToolPreviewPreferenceStore.isOpen(newId, defaults: defaults)
            if isExplicitOpen != restored { isExplicitOpen = restored }
        }
        sessionId = newId
    }

    func setOpen(_ open: Bool) {
        if let sessionId, !sessionId.isEmpty {
            ToolPreviewPreferenceStore.write(open, sessionId: sessionId, defaults: defaults)
            NotificationCenter.default.post(name: Self.changed, object: defaults, userInfo: ["id": sessionId])
        }
        if isExplicitOpen != open { isExplicitOpen = open }
    }

    /// Clearing a conversation forgets its open choice and hides the preview.
    /// The VM keeps its session ID, so future explicit taps can be saved again.
    func reset() {
        setOpen(false)
    }
}
