import SwiftUI

/// Read an existing assignment only. A view must never advance the pool cursor.
struct R29CreditRoute: Hashable {
    let session: String
    let instance: String
    let accountID: String
    let modelID: String

    @MainActor static func current(_ vm: AIChatViewModel, session: String) -> Self? {
        guard !vm.isLoadingSession, vm.sessionId == session, !vm.isHelper,
              !vm.r20WillUsePrivateStorage, let entry = vm.resolveCurrentEntry() else { return nil }
        let instance = entry.providerInstanceId
        let id: String
        if let region = R26Pool.region(instance) {
            guard let bound = R26Pool.current(region, sessionID: session),
                  R26Pool.members(region).contains(bound),
                  R26Pool.knownModel(entry.model.id, accountID: bound) else { return nil }
            id = bound
        } else if let fixed = R25Buddy.accountID(instance) {
            id = fixed
        } else { return nil }
        return Self(session: session, instance: instance, accountID: id, modelID: entry.model.id)
    }

    static func compact(_ value: Double) -> String? {
        guard value.isFinite, value >= 0 else { return nil }
        if value >= 100_000 { return value.formatted(.number.notation(.compactName).precision(.fractionLength(0...1))) }
        return value.formatted(.number.grouping(.never).precision(.fractionLength(0...3)))
    }
}

@MainActor final class R29CreditMeter {
    static let shared = R29CreditMeter()
    private var lastQuery: [String: TimeInterval] = [:]
    private var recent: [R25Region: (String, String)] = [:]
    private var loading: [String: UUID] = [:]

    func lastModel(in region: R25Region) -> String? { recent[region]?.1 }
    func invalidate(_ id: String) {
        loading[id] = nil
        lastQuery[id] = nil
        recent = recent.filter { $0.value.0 != id }
    }

    func reading(_ route: R29CreditRoute, afterTurn: Bool) async -> String? {
        let id = route.accountID
        guard !Task.isCancelled, let account = try? await R25Vault.shared.accounts().first(where: { $0.id == id }),
              !Task.isCancelled, !account.isAPIKey, R26Pool.isLocallyUsable(account, region: account.region),
              R26Pool.region(route.instance).map({ $0 == account.region }) ?? true else { return nil }
        recent[account.region] = (id, route.modelID)
        let cache = R28RegionRefresh.shared
        func display() -> String? {
            guard let raw = cache.cachedBalance(for: account, freshOnly: true) else { return nil }
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            return formatter.number(from: raw).flatMap { R29CreditRoute.compact($0.doubleValue) }
        }
        let now = ProcessInfo.processInfo.systemUptime
        if !afterTurn, let cached = display() { return cached }
        guard loading[id] == nil, now - (lastQuery[id] ?? -60) >= 30 else { return display() }
        let token = UUID()
        loading[id] = token
        defer { if loading[id] == token { loading[id] = nil } }
        guard let raw = try? await R25Buddy.balance(account), !Task.isCancelled,
              let live = try? await R25Vault.shared.accounts().first(where: { $0.id == id }),
              live.accessToken == account.accessToken, loading[id] == token, !Task.isCancelled else {
            if !Task.isCancelled, loading[id] == token { lastQuery[id] = now; return display().map { "≈" + $0 } }
            return nil
        }
        lastQuery[id] = now
        cache.storeBalance(raw, for: account)
        return display()
    }
}

@MainActor struct R29CreditStrip: View {
    let route: R29CreditRoute
    let telemetry: SessionTelemetry
    let processing: Bool
    let details: () -> Void
    @State private var credit: String?
    @State private var observedTurn = false
    @State private var revision = 0
    @Environment(\.scenePhase) private var phase

    var body: some View {
        SessionTelemetryBar(telemetry: telemetry, onOpenDetails: details, credits: credit)
            .onReceive(NotificationCenter.default.publisher(for: .r28RegionRefreshed)) { note in
                if let region = note.object as? R25Region, region == R26Pool.region(route.instance) { revision &+= 1 }
            }
            .task(id: Request(processing: processing, active: phase == .active, revision: revision)) {
                guard phase == .active else { return }
                if processing { observedTurn = true; return }
                let result = await R29CreditMeter.shared.reading(route, afterTurn: observedTurn)
                guard !Task.isCancelled else { return }
                credit = result
                observedTurn = false
            }
    }

    private struct Request: Equatable {
        let processing: Bool
        let active: Bool
        let revision: Int
    }
}
