import Foundation
import Combine

/// Local passive evidence from ordinary pooled chats. No message, model, URL,
/// session identifier, account alias, or credential is persisted.
@MainActor final class R32AccountHealth: ObservableObject {
    static let shared = R32AccountHealth()
    struct Incident: Codable, Equatable {
        let version: UUID?
        let expired: Bool
        let date: Date
    }
    private let defaults: UserDefaults
    private var volatile: [String: Incident] = [:]
    private var latest: [String: Date] = [:]
    @Published private(set) var revision: UInt = 0

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    private func key(_ id: String) -> String { "r32.workbuddy.authFailure." + id }

    func incident(for account: R25Account) -> Incident? {
        let saved = volatile[account.id] ?? defaults.data(forKey: key(account.id)).flatMap {
            try? JSONDecoder().decode(Incident.self, from: $0)
        }
        guard let saved, saved.version == account.authorizationVersion else { return nil }
        return saved
    }

    func record(_ failure: R25Buddy.Failure, ticket: R25Vault.SendTicket) {
        guard failure == .unauthorized || failure == .expired,
              ticket.started >= (latest[ticket.id] ?? .distantPast) else { return }
        latest[ticket.id] = ticket.started
        let issue = Incident(version: ticket.authorization, expired: failure == .expired, date: Date())
        volatile[ticket.id] = issue
        if issue.version != nil, let data = try? JSONEncoder().encode(issue) {
            defaults.set(data, forKey: key(ticket.id))
        }
        revision &+= 1
    }

    func clear(_ id: String, started: Date = Date()) {
        guard started >= (latest[id] ?? .distantPast) else { return }
        latest[id] = started
        let prior = volatile.removeValue(forKey: id)
        guard prior != nil || defaults.object(forKey: key(id)) != nil else { return }
        defaults.removeObject(forKey: key(id))
        revision &+= 1
    }
}
