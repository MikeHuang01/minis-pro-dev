import ActivityKit
import Foundation

/// Main-app-only lifecycle owner for call Live Activities.
@available(iOS 16.1, *)
@MainActor
enum R29CallActivityController {
    static func start(
        callID: UUID,
        startedAt: Date,
        status: R29CallActivityAttributes.ContentState.Status = .connecting
    ) async throws {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let attributes = R29CallActivityAttributes(callID: callID, startedAt: startedAt)
        let state = R29CallActivityAttributes.ContentState(status: status, updatedAt: Date())
        if #available(iOS 16.2, *) {
            _ = try Activity.request(
                attributes: attributes,
                content: ActivityContent(state: state, staleDate: nil),
                pushType: nil
            )
        } else {
            _ = try Activity.request(attributes: attributes, contentState: state, pushType: nil)
        }
    }

    static func update(callID: UUID, status: R29CallActivityAttributes.ContentState.Status) async {
        let state = R29CallActivityAttributes.ContentState(status: status, updatedAt: Date())
        for activity in Activity<R29CallActivityAttributes>.activities where activity.attributes.callID == callID {
            if #available(iOS 16.2, *) {
                await activity.update(ActivityContent(state: state, staleDate: nil))
            } else {
                await activity.update(using: state)
            }
        }
    }

    static func end(callID: UUID, status: R29CallActivityAttributes.ContentState.Status = .ended) async {
        let state = R29CallActivityAttributes.ContentState(status: status, updatedAt: Date())
        for activity in Activity<R29CallActivityAttributes>.activities where activity.attributes.callID == callID {
            if #available(iOS 16.2, *) {
                await activity.end(ActivityContent(state: state, staleDate: nil), dismissalPolicy: .immediate)
            } else {
                await activity.end(using: state, dismissalPolicy: .immediate)
            }
        }
    }
}