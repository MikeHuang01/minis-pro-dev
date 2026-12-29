import Foundation

// R20 U6 pure scroll state and viewport anchor stability policies.
// Foundation-only and deterministic; no UIKit layout or device timing claims.

enum StreamingTopScrollHoldPhase: Equatable, Sendable {
    case idle
    case statusBarJump
}

/// Single owner of the transient status-bar jump hold. `shouldScrollToTop` is
/// the earliest UIKit intent signal; entering the hold there withdraws the
/// auto-follow pin, load clamp and previously queued follow jobs. Only an
/// explicit manual jump-to-bottom or a fresh session bind clears it. Natural
/// settling near the bottom while browsing does NOT silently resume streaming.
struct StreamingTopScrollCoordinator {
    private(set) var phase: StreamingTopScrollHoldPhase = .idle
    private(set) var jumpGeneration: UInt64 = 0
    /// Bumped whenever queued follow/load work must be abandoned.
    private(set) var followEpoch: UInt64 = 0

    var isHolding: Bool { phase == .statusBarJump }
    var canStreamingFollow: Bool { phase == .idle }

    /// Returns a generation for this status-bar request. Repeated UIKit
    /// callbacks for the same active jump coalesce to the same generation.
    @discardableResult
    mutating func shouldScrollToTop() -> UInt64 {
        if phase == .statusBarJump { return jumpGeneration }
        phase = .statusBarJump
        jumpGeneration &+= 1
        followEpoch &+= 1
        return jumpGeneration
    }

    /// UIKit reports completion. It never clears the hold: completion alone is
    /// not proof the reader manually returned to the bottom.
    mutating func didScrollToTop() {
        guard phase == .statusBarJump else { return }
        // Keep jumpGeneration as the identity of the last completed jump; the
        // hold is the state that remains active while the reader inspects top.
        followEpoch &+= 1
    }

    /// User touch/trackpad drag while the jump is settling cancels the jump
    /// hold. The coordinator stays in browsing mode; only an explicit bottom
    /// action resumes streaming follow.
    mutating func userBeganDragging() {
        if phase == .statusBarJump {
            phase = .idle
            followEpoch &+= 1
        }
    }

    /// Explicit "back to bottom" is the only path that resumes follow.
    mutating func manualJumpToBottom() {
        phase = .idle
        followEpoch &+= 1
    }

    /// VM rebind or view teardown. No hold or queued job survives.
    mutating func invalidate() {
        phase = .idle
        jumpGeneration &+= 1
        followEpoch &+= 1
    }

    func isCurrentJump(_ generation: UInt64) -> Bool {
        phase == .statusBarJump && jumpGeneration == generation
    }

    func isCurrentFollow(_ generation: UInt64) -> Bool {
        phase == .idle && followEpoch == generation
    }
}

enum ScrollCorrectionOwner: Equatable, Sendable {
    case pagination
    case heightCommit
    case statusBarTop
}

/// U6 viewport stability. Capture the anchor before height corrections are
/// consumed, then correct once after layout. If the original item disappeared,
/// pick the nearest surviving neighbor (prefer below, then above) and clamp the
/// final offset to legal bounds.
struct ScrollViewportAnchorPolicy {
    struct ItemPosition<Item: Hashable>: Equatable {
        let item: Item
        let minY: CGFloat
        let height: CGFloat

        init(item: Item, minY: CGFloat, height: CGFloat) {
            self.item = item
            self.minY = minY
            self.height = height
        }
    }

    struct Anchor<Item: Hashable>: Equatable {
        let item: Item
        let screenOffset: CGFloat
        let sourceOrder: [Item]
    }

    struct Correction<Item: Hashable>: Equatable {
        let anchor: Item
        let targetOffsetY: CGFloat
        let usedNeighbor: Bool
    }

    /// Keeps one logical owner when pagination and a height commit overlap.
    /// A later request supersedes the prior owner; stale completion is ignored.
    struct OwnershipGate {
        private(set) var owner: ScrollCorrectionOwner?
        private(set) var epoch: UInt64 = 0

        @discardableResult
        mutating func begin(_ owner: ScrollCorrectionOwner) -> UInt64 {
            epoch &+= 1
            self.owner = owner
            return epoch
        }

        func isCurrent(_ epoch: UInt64) -> Bool { self.epoch == epoch }

        mutating func finish(_ epoch: UInt64) {
            guard self.epoch == epoch else { return }
            self.owner = nil
        }

        mutating func invalidate() {
            epoch &+= 1
            owner = nil
        }
    }

    static func capture<Item: Hashable>(items: [ItemPosition<Item>], viewportMinY: CGFloat, offsetY: CGFloat) -> Anchor<Item>? {
        guard !items.isEmpty else { return nil }
        let ordered = items.sorted { $0.minY < $1.minY }
        let firstVisible = ordered.first { $0.minY + $0.height > viewportMinY } ?? ordered.last!
        let screenOffset = firstVisible.minY - offsetY
        return Anchor(item: firstVisible.item, screenOffset: screenOffset, sourceOrder: ordered.map(\.item))
    }

    /// Computes the single post-layout offset correction. Returns nil when no
    /// correction is needed (< 0.5pt), so callers do not churn contentOffset.
    static func correction<Item: Hashable>(after items: [ItemPosition<Item>], anchor: Anchor<Item>,
                           minOffsetY: CGFloat, maxOffsetY: CGFloat) -> Correction<Item>? {
        guard !items.isEmpty else { return nil }
        let ordered = items.sorted { $0.minY < $1.minY }
        var chosen: ItemPosition<Item>?
        var usedNeighbor = false
        if let exact = ordered.first(where: { $0.item == anchor.item }) {
            chosen = exact
        } else {
            let sourceIndex = anchor.sourceOrder.firstIndex(of: anchor.item)
            if let sourceIndex {
                var distance = 1
                while distance < anchor.sourceOrder.count {
                    let next = sourceIndex + distance
                    if next < anchor.sourceOrder.count,
                       let hit = ordered.first(where: { $0.item == anchor.sourceOrder[next] }) {
                        chosen = hit; usedNeighbor = true; break
                    }
                    let previous = sourceIndex - distance
                    if previous >= 0,
                       let hit = ordered.first(where: { $0.item == anchor.sourceOrder[previous] }) {
                        chosen = hit; usedNeighbor = true; break
                    }
                    distance += 1
                }
            }
            if chosen == nil {
                // Anchor did not exist in the prior visible source ordering:
                // fall back to the first visible item at the same viewport Y.
                let targetY = anchor.screenOffset
                chosen = ordered.min { abs($0.minY - targetY) < abs($1.minY - targetY) }
                usedNeighbor = true
            }
        }
        guard let chosen else { return nil }
        let lower = min(minOffsetY, maxOffsetY)
        let target = min(max(chosen.minY - anchor.screenOffset, lower), maxOffsetY)
        return Correction(anchor: chosen.item, targetOffsetY: target, usedNeighbor: usedNeighbor)
    }

    static func shouldApply<Item: Hashable>(_ correction: Correction<Item>?, currentOffsetY: CGFloat) -> Bool {
        guard let correction else { return false }
        return abs(correction.targetOffsetY - currentOffsetY) >= 0.5
    }
}
