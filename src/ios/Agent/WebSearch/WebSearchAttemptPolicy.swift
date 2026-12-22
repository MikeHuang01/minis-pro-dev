import Foundation

/// Pure, Foundation-only bookkeeping for ONE `web_search` tool call: which
/// attempts may be sent, and how much of the call's time budget is left.
///
/// Why this exists (R16 N1): `WebSearchService.search` walks its candidate
/// entries one by one and, on failure, moves to the next candidate. With a
/// Search API selected, EVERY candidate resolves to the same independent
/// adapter (Tavily/Brave/Exa read one global key and one global provider), so
/// a group of five models could spend five paid requests on the identical
/// query. The same applies to two entries of the same provider/instance that
/// resolve to the same native adapter against the same route.
///
/// The rule is deliberately narrow, and it is NOT "dedupe by query":
///
///   adapter + configuration generation + route + query + result count
///
/// Everything except `query`/`resultCount` describes the request the app would
/// actually put on the wire:
///   * `adapter`      — who gets the call (`tavily`, `anthropic`, …). Two
///                      different native adapters are different requests even
///                      for the same query, and their ORDER is preserved.
///   * `configGeneration` — `ProviderConfigStore.configRevision`. A provider
///                      that was re-pointed (key, base URL, enabled state)
///                      between two candidates makes a genuinely different
///                      request; a generation bump must not be swallowed.
///   * `route`        — the Network route the tagged session resolves to.
///                      Direct and a SOCKS entry are different round trips.
///
/// What it must never do: suppress a different native model/provider. Two
/// candidates that resolve to *different* adapters are never equivalent, so
/// their order and their separate attempts survive untouched.
///
/// Foundation-only on purpose: the CI host compiles this file together with
/// `R18WebSearchAttemptPolicyTests` and runs the decisions for real (no
/// SwiftUI, Keychain, or network).
struct WebSearchAttemptDeduper {

    /// Identity of one attempt inside a single call.
    struct Key: Hashable {
        let adapter: String
        let configGeneration: UInt
        let route: String
        let query: String
        let resultCount: Int
    }

    /// Keys already sent in this call, in first-attempt order.
    private(set) var attempted: Set<Key> = []
    /// Attempts that were allowed (i.e. requests the caller may send).
    private(set) var allowed = 0
    /// Attempts refused as an exact repeat of an earlier one.
    private(set) var dedupedCount = 0

    /// Record an attempt. `true` = send it; `false` = this exact request has
    /// already been made in THIS call, so sending it again would be a duplicate
    /// (and, for a paid source, a duplicate charge).
    mutating func begin(_ key: Key) -> Bool {
        guard attempted.insert(key).inserted else {
            dedupedCount += 1
            return false
        }
        allowed += 1
        return true
    }

    func contains(_ key: Key) -> Bool { attempted.contains(key) }

    /// Build a key from what actually goes on the wire.
    static func key(adapter: String,
                    configGeneration: UInt,
                    route: String,
                    query: String,
                    resultCount: Int) -> Key {
        Key(adapter: adapter.lowercased(),
            configGeneration: configGeneration,
            route: normalizeRoute(route),
            query: normalizeQuery(query),
            resultCount: resultCount)
    }

    /// The query as the adapter will send it: surrounding whitespace is already
    /// trimmed by `search`, and internal whitespace runs collapse to one space.
    /// Case is NOT folded — some engines treat "Swift" and "swift" differently,
    /// so they are left as two distinct (paid) questions.
    static func normalizeQuery(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains(where: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }) else {
            return trimmed
        }
        var out = ""
        var pendingSpace = false
        for ch in trimmed {
            if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" {
                pendingSpace = true
                continue
            }
            if pendingSpace && !out.isEmpty { out.append(" ") }
            pendingSpace = false
            out.append(ch)
        }
        return out
    }

    /// Route names come from `NetworkRuntime`; "" and "default" both mean "the
    /// app's default route", which is one route, not two.
    static func normalizeRoute(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? "default" : trimmed
    }
}

/// The wall-clock budget of ONE `web_search` call, with an injected clock so
/// the deadline logic is testable without sleeping.
///
/// R16 N1 requires the loop to check cancellation and the remaining time
/// around every `await`; a candidate list of five, each with its own 45s
/// timeout, could otherwise hold a chat turn for minutes after the user
/// stopped it. `slice(perAttempt:)` returns the timeout to actually give the
/// next HTTP request: the adapter's own timeout, capped by what is left.
struct WebSearchBudget {

    /// No attempt is started with less than this much time left: a request
    /// that cannot finish is just a guaranteed timeout plus its latency.
    static let minimumSlice: TimeInterval = 1
    /// Whole-call ceiling. Independent APIs were 30s each and native 45s each;
    /// three candidates could reach 2¼ minutes on one tool call.
    static let defaultTotal: TimeInterval = 100

    let total: TimeInterval
    let startedAt: Date
    private let clock: @Sendable () -> Date

    init(total: TimeInterval = WebSearchBudget.defaultTotal,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.total = total
        self.clock = now
        self.startedAt = now()
    }

    var spent: TimeInterval { max(0, clock().timeIntervalSince(startedAt)) }
    var remaining: TimeInterval { max(0, total - spent) }
    var isExhausted: Bool { remaining < Self.minimumSlice }

    /// The timeout for the next HTTP attempt, or nil when the call is out of
    /// time (or already cancelled) and no further request may start.
    func slice(perAttempt: TimeInterval) -> TimeInterval? {
        guard !Task.isCancelled, !isExhausted else { return nil }
        return min(perAttempt, remaining)
    }

    /// Cancellation is a distinct outcome from "every source failed", so the
    /// caller stops the loop instead of appending another candidate error.
    func checkCancellation() throws {
        if Task.isCancelled { throw CancellationError() }
    }
}
