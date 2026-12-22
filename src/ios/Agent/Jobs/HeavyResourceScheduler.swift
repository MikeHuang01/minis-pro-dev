import Foundation

/// Foundation-only cooperative scheduler for scarce heavy resources.
/// Callers must hold a lease only while actively doing work; waiting on child/user
/// input should happen before acquire or after release.
actor HeavyResourceScheduler {
    enum Resource: Hashable { case network, fileDecode, terminal }
    struct Lease: Sendable { fileprivate let id: UUID; fileprivate let resource: Resource }
    private struct Waiter { let id: UUID; let priority: Int; let enqueued: Date; let continuation: CheckedContinuation<Lease, Never> }
    static let shared = HeavyResourceScheduler()
    private var limits: [Resource:Int] = [.network: 3, .fileDecode: 2, .terminal: 1]
    private var active: [Resource:Int] = [:]
    private var queues: [Resource:[Waiter]] = [:]
    private var paused = false

    func setLimit(_ limit: Int, for resource: Resource) { limits[resource] = max(1, limit); pump(resource) }
    func setPaused(_ value: Bool) { paused = value; if !value { for r in limits.keys { pump(r) } } }
    func acquire(_ resource: Resource, priority: Int = 0) async -> Lease {
        await withCheckedContinuation { continuation in
            let waiter = Waiter(id: UUID(), priority: priority, enqueued: Date(), continuation: continuation)
            queues[resource, default: []].append(waiter); pump(resource)
        }
    }
    func withLease<T: Sendable>(_ resource: Resource, priority: Int = 0, operation: @Sendable () async throws -> T) async rethrows -> T {
        let lease = await acquire(resource, priority: priority)
        defer { release(lease) }
        return try await operation()
    }
    func release(_ lease: Lease) { active[lease.resource, default: 1] -= 1; pump(lease.resource) }
    private func pump(_ resource: Resource) {
        guard !paused else { return }
        let used = active[resource, default: 0], limit = limits[resource, default: 1]
        guard used < limit, var q = queues[resource], !q.isEmpty else { return }
        let now = Date()
        q.sort { (a,b) in
            let ap = Double(a.priority) + now.timeIntervalSince(a.enqueued) / 10.0
            let bp = Double(b.priority) + now.timeIntervalSince(b.enqueued) / 10.0
            return ap == bp ? a.enqueued < b.enqueued : ap > bp
        }
        let w = q.removeFirst(); queues[resource] = q; active[resource, default: 0] = used + 1
        w.continuation.resume(returning: Lease(id: w.id, resource: resource))
    }
}

struct TerminalOutputBackpressure {
    let highWatermark: Int
    let lowWatermark: Int
    let sliceBytes: Int
    init(highWatermark: Int = 256 * 1024, lowWatermark: Int = 64 * 1024, sliceBytes: Int = 16 * 1024) {
        self.highWatermark = max(lowWatermark, highWatermark); self.lowWatermark = max(1, lowWatermark); self.sliceBytes = max(1, sliceBytes)
    }
    func shouldSchedule(bufferedBytes: Int, drainScheduled: Bool) -> Bool { !drainScheduled && bufferedBytes > 0 }
    func nextSlice(from data: Data) -> (Data, Data) {
        guard data.count > sliceBytes else { return (data, Data()) }
        return (Data(data.prefix(sliceBytes)), Data(data.dropFirst(sliceBytes)))
    }
    func canAccept(bufferedBytes: Int) -> Bool { bufferedBytes < highWatermark }
    func shouldResume(bufferedBytes: Int) -> Bool { bufferedBytes <= lowWatermark }
}
