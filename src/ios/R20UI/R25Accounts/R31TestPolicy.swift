import Foundation

/// Policy for explicit, lightweight account tests. None of these decisions performs I/O.
enum R31TestPolicy {
    static let autoMetadataKey = "r31.workbuddy.autoMetadata"
    static let previousAutoMetadataKey = "r26.workbuddy.autoMetadata"
    static let staleAfter: TimeInterval = 24 * 60 * 60

    static func migrateAutoMetadata(in defaults: UserDefaults) {
        // The previous opt-in does not carry over. An explicit new opt-in survives migration.
        if defaults.object(forKey: previousAutoMetadataKey) != nil {
            defaults.removeObject(forKey: previousAutoMetadataKey)
        }
    }

    static func isStale(_ date: Date, at now: Date) -> Bool {
        now.timeIntervalSince(date) >= staleAfter
    }

    enum Target: Equatable {
        case freeOnly, exact(String)

        init(choice: String, lastModel: String?) {
            if choice.hasPrefix("id:") { self = .exact(String(choice.dropFirst(3))) }
            else if choice == "auto", let lastModel { self = .exact(lastModel) }
            else { self = .freeOnly }
        }
    }

    enum Price: Equatable {
        case free, paid, unknown

        init(reportedFree: Bool?) {
            switch reportedFree {
            case true?: self = .free
            case false?: self = .paid
            case nil: self = .unknown
            }
        }
    }

    struct Scope: Codable, Hashable {
        let region: R25Region
        let accountID: String
        let authorizationVersion: UUID?
        let modelID: String
    }

    static func chooseModel(target: Target, available: [String], prices: [String: Price]) -> String? {
        switch target {
        case .exact(let id): return available.contains(id) ? id : nil
        case .freeOnly: return available.first { prices[$0] == .free }
        }
    }

    static func needsConfirmation(price: Price, scope: Scope, authorized: Set<Scope>) -> Bool {
        price != .free && !authorized.contains(scope)
    }

    static func durableScopes(_ scopes: Set<Scope>, region: R25Region) -> Set<Scope> {
        Set(scopes.filter { $0.region == region && $0.authorizationVersion != nil })
    }

    static func orderedIDs(current: [String], saved: [String]) -> [String] {
        var remaining = Set(current)
        return (saved + current).filter { remaining.remove($0) != nil }
    }
}
