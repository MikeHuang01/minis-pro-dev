import OSLog

/// International inference diagnostics contain only a fixed stage and an
/// optional HTTP status. They never alter the error used by retry and quota logic.
enum R31BuddyDiagnostics {
    enum Stage: String, Sendable {
        case requestFormat = "request_format"
        case connect, http, stream
    }

    private static let logger = Logger(subsystem: "Minis", category: "WorkBuddyInternational")

    static func message(_ stage: Stage, status: Int? = nil) -> String {
        let label = "stage=" + stage.rawValue
        guard stage == .http, let status, (100...599).contains(status) else { return label }
        return label + " status=" + String(status)
    }

    static func record(_ stage: Stage, status: Int? = nil) {
        logger.notice("\(message(stage, status: status), privacy: .public)")
    }
}
