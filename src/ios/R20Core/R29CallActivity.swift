import ActivityKit
import AppIntents
import Foundation

enum R29CallControlAction: String, AppEnum, Codable, Sendable {
    case pause, resume, end

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Call control")
    static let caseDisplayRepresentations: [R29CallControlAction: DisplayRepresentation] = [
        .pause: "Pause", .resume: "Resume", .end: "End"
    ]
}

/// In-process, UUID-scoped routing. Only the app installs a live handler.
@MainActor
enum R29CallControlBridge {
    private static var activeCallID: UUID?
    private static var activeHandler: (@MainActor @Sendable (R29CallControlAction) -> Void)?

    static func install(callID: UUID, handler: @escaping @MainActor @Sendable (R29CallControlAction) -> Void) {
        activeCallID = callID
        activeHandler = handler
    }

    static func uninstall(callID: UUID) {
        guard activeCallID == callID else { return }
        activeCallID = nil
        activeHandler = nil
    }

    static func dispatch(callID: UUID, action: R29CallControlAction) {
        guard activeCallID == callID, let activeHandler else { return }
        activeHandler(action)
    }
}

@available(iOS 17.0, *)
struct R29CallControlIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Control voice call"
    static let description = IntentDescription("Pause, resume, or end the active voice call.")
    static let openAppWhenRun = false
    @Parameter(title: "Call ID") var callID: String
    @Parameter(title: "Action") var action: R29CallControlAction

    init() { self.callID = ""; self.action = .pause }
    init(callID: UUID, action: R29CallControlAction) { self.callID = callID.uuidString; self.action = action }

    func perform() async throws -> some IntentResult {
        guard let id = UUID(uuidString: callID) else { return .result() }
        await MainActor.run { R29CallControlBridge.dispatch(callID: id, action: action) }
        return .result()
    }
}

/// Private, content-free Live Activity metadata for one realtime voice call.
struct R29CallActivityAttributes: Codable {
    var callID: UUID
    var startedAt: Date

    struct ContentState: Codable, Hashable {
        enum Status: String, Codable {
            case connecting
            case active
            case paused
            case ended
            case failed
        }
        var status: Status
        var updatedAt: Date
    }
}

@available(iOS 16.1, *)
extension R29CallActivityAttributes: ActivityAttributes {}
