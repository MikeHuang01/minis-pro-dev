import Foundation

struct R20ShellTiming {
    let timeout: TimeInterval
    let delayNanoseconds: UInt64

    init(arguments: [String: Any], defaultTimeout: TimeInterval) throws {
        timeout = try ValidatedToolTiming.timeoutSeconds(from: arguments["timeout"], default: defaultTimeout)
        delayNanoseconds = try ValidatedToolTiming.delayNanoseconds(from: arguments["delay"])
    }
}

/// The VM stop button cancels only sleeps registered by that VM. Cancelling a
/// parent task is independent and propagates directly to its own sleep.
@MainActor
final class R20ToolDelayRegistry {
    static let shared = R20ToolDelayRegistry()
    private var waits: [ObjectIdentifier: [UUID: Task<Void, Error>]] = [:]

    func wait(owner: ObjectIdentifier, nanoseconds: UInt64) async throws {
        let id = UUID()
        let sleeper = Task { try await Task.sleep(nanoseconds: nanoseconds) }
        waits[owner, default: [:]][id] = sleeper
        defer {
            waits[owner]?[id] = nil
            if waits[owner]?.isEmpty == true { waits[owner] = nil }
        }
        try await withTaskCancellationHandler {
            try await sleeper.value
            try Task.checkCancellation()
        } onCancel: {
            sleeper.cancel()
        }
    }

    func cancelAll(owner: ObjectIdentifier) {
        guard let sleepers = waits.removeValue(forKey: owner) else { return }
        for sleeper in sleepers.values {
            sleeper.cancel()
        }
    }
}
