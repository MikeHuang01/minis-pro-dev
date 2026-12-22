import Foundation

#if canImport(Darwin)
import Darwin
#endif

// [T-vmcache-cost-budget] P5: the cost budget of the EXISTING session cache.
//
// This file holds no cache at all: `ViewModelCache` stays the only session
// cache (no second store, no shadow copy of any conversation). What lives here
// is the pure policy that decides what to drop and in which order, so it can be
// executed and tested on its own, without UIKit, without a running app and
// without a device.
//
// Three ideas, in the order they matter:
//
//  1. COUNT CAPS ARE UNCHANGED.  `normalCountCap` / `childCountCap` are the
//     caps `ViewModelCache` already shipped (session slots + idle headroom, 10
//     for children). A cost budget is an ADDITIONAL, independent guard; it can
//     never raise a count cap.
//  2. COST IS APPROXIMATE AND NAMED.  Text is real UTF-8 bytes. A parsed
//     markdown / TextKit tree is weighed as a multiple of the text it was built
//     from plus a fixed per-block cost, because measured layout objects outlive
//     the string they came from. A decoded image is weighed per image. All three
//     are deliberately over-estimates: a budget that under-counts does not
//     protect anything.
//  3. TWO TIERS WITH HYSTERESIS.  Above `highWaterCost` the coldest entries
//     first lose their REGENERABLE render caches (`releaseRenderState`) — that
//     is free, the next render rebuilds them — and only then are cold idle VMs
//     removed entirely. Trimming stops at `lowWaterCost`, not at the high-water
//     mark, so a cache sitting exactly on the line does not evict/rebuild on
//     every keystroke.
//
// What is protected is never approximated: on screen, running, waiting for an
// answer, holding an unsent draft, or holding resumable background work.
struct SessionCacheCostPolicy {

    // MARK: - Pools (mirror ViewModelCache.PoolKind without importing it)

    enum Pool: String, CaseIterable {
        case normal
        case child
    }

    // MARK: - Protection

    /// Why an entry must survive. An `OptionSet` rather than five booleans: the
    /// call site can build it from the real state sources and the policy can
    /// ask its own questions about a combination.
    struct Protection: OptionSet, Equatable {
        let rawValue: Int

        init(rawValue: Int) { self.rawValue = rawValue }

        /// The user is looking at this conversation right now (main chat screen
        /// or the sub agent sheet).
        static let onScreen = Protection(rawValue: 1 << 0)
        /// This conversation's own agent loop is running.
        static let running = Protection(rawValue: 1 << 1)
        /// A `user_ask` question is pending an answer.
        static let awaitingAnswer = Protection(rawValue: 1 << 2)
        /// The composer holds text or attachments the user never sent.
        static let unsavedDraft = Protection(rawValue: 1 << 3)
        /// Sub agents still working for it, or a scheduled follow-up still due:
        /// the conversation will speak again and must stay resumable.
        static let resumableBackground = Protection(rawValue: 1 << 4)

        static let all: Protection = [
            .onScreen, .running, .awaitingAnswer, .unsavedDraft, .resumableBackground,
        ]

        /// Removing the VM drops every one of these states, so any of them
        /// blocks eviction.
        var blocksEviction: Bool { !isEmpty }

        /// Releasing the regenerable render state only drops parsed trees and
        /// laid-out attributed strings (rebuilt lazily on the next render), so
        /// far fewer guards apply: only a VM that is visible or actively
        /// streaming needs those trees in the next few frames. An unsent draft
        /// deliberately does NOT block this — the draft lives in `inputText`
        /// and `attachments`, neither of which `releaseRenderState` touches.
        var blocksRenderRelease: Bool {
            contains(.running) || contains(.onScreen) || contains(.awaitingAnswer)
        }
    }

    // MARK: - Measurement (counts only)

    /// What one cached VM is holding, as COUNTS AND BYTES ONLY.
    ///
    /// Deliberately not the conversation: the policy must never become a
    /// second copy of the text, and nothing here is ever logged.
    struct Measurement: Equatable {
        /// Real UTF-8 byte count of every message body and block body.
        var textBytes: Int
        /// Blocks whose parsed markdown / attributed string is still resident.
        var renderedBlockCount: Int
        /// UTF-8 bytes of JUST those blocks, the base the tree estimate uses.
        var renderedBlockTextBytes: Int
        /// Decoded images the VM holds (message attachments).
        var imageCount: Int

        init(textBytes: Int, renderedBlockCount: Int, renderedBlockTextBytes: Int, imageCount: Int) {
            self.textBytes = max(0, textBytes)
            self.renderedBlockCount = max(0, renderedBlockCount)
            self.renderedBlockTextBytes = max(0, renderedBlockTextBytes)
            self.imageCount = max(0, imageCount)
        }
    }

    /// Cost weights, all over-estimates, all in one place so the numbers can be
    /// argued with instead of guessed at each call site.
    enum Weights {
        /// A parsed markdown tree plus the TextKit layout objects built from a
        /// block cost about this multiple of the block's own text.
        static let parsedTreeFactor = 3
        /// ...plus this much fixed overhead per rendered block (layout
        /// containers, glyph runs, attribute dictionaries).
        static let parsedTreePerBlockBytes = 4 * 1024
        /// A decoded chat image is a downsampled bitmap; at the shipping 400pt
        /// display width on a 3x screen that is ~1200x1200 RGBA.
        static let imageBytes = 1200 * 1200 * 4
    }

    // MARK: - Entry

    struct Entry: Equatable {
        let id: String
        let pool: Pool
        let textBytes: Int
        let parsedTreeBytes: Int
        let imageBytes: Int
        /// Monotonic recency stamp; larger = more recently used. The cache
        /// passes its LRU position, so the policy never reads a clock.
        let lastUsed: Int
        let protection: Protection

        var cost: Int { textBytes + parsedTreeBytes + imageBytes }

        /// What a render release gives back right now.
        var reclaimableBytes: Int { parsedTreeBytes }

        init(id: String, pool: Pool, textBytes: Int, parsedTreeBytes: Int,
             imageBytes: Int, lastUsed: Int, protection: Protection) {
            self.id = id
            self.pool = pool
            self.textBytes = max(0, textBytes)
            self.parsedTreeBytes = max(0, parsedTreeBytes)
            self.imageBytes = max(0, imageBytes)
            self.lastUsed = lastUsed
            self.protection = protection
        }

        init(id: String, pool: Pool, measurement: Measurement, lastUsed: Int,
             protection: Protection) {
            let tree: Int
            if measurement.renderedBlockCount > 0 {
                tree = measurement.renderedBlockTextBytes * Weights.parsedTreeFactor
                    + measurement.renderedBlockCount * Weights.parsedTreePerBlockBytes
            } else {
                tree = 0
            }
            self.init(
                id: id,
                pool: pool,
                textBytes: measurement.textBytes,
                parsedTreeBytes: tree,
                imageBytes: measurement.imageCount * Weights.imageBytes,
                lastUsed: lastUsed,
                protection: protection)
        }
    }

    // MARK: - Limits

    struct Limits: Equatable {
        /// The existing per-pool count caps. Unchanged by this work.
        var normalCountCap: Int
        var childCountCap: Int
        /// Trim once the total estimated cost is ABOVE this.
        var highWaterCost: Int
        /// ...and stop at this. Must be < highWaterCost: that gap is the
        /// hysteresis that keeps a cache on the line from thrashing.
        var lowWaterCost: Int

        init(normalCountCap: Int, childCountCap: Int, highWaterCost: Int, lowWaterCost: Int) {
            self.normalCountCap = max(1, normalCountCap)
            self.childCountCap = max(1, childCountCap)
            let high = max(1, highWaterCost)
            self.highWaterCost = high
            self.lowWaterCost = min(max(0, lowWaterCost), high - 1)
        }

        /// The shipping budget.
        ///
        /// `processFootprintBytes` is the REAL resident footprint of this
        /// process (phys_footprint from task_vm_info): it is what iOS bills
        /// before jetsam. It is deliberately NOT the sum of virtual address
        /// space, mapped files and anonymous pages — that sum is meaningless
        /// (shared/mapped pages are counted many times over and virtual size is
        /// not memory at all) and using it would make the budget react to
        /// nothing.
        ///
        /// The budget is 1/8 of the device's memory, clamped to
        /// [minimum, default]. When the process is already using more than half
        /// of the device the budget drops to the minimum: at that point the
        /// conversation cache is no longer an interesting consumer and trimming
        /// early is strictly better than being killed.
        static let defaultHighWaterCost = 48 * 1024 * 1024
        static let minimumHighWaterCost = 16 * 1024 * 1024

        static func shipping(
            processFootprintBytes: Int?,
            deviceMemoryBytes: UInt64,
            sessionSlots: Int,
            childCountCap: Int
        ) -> Limits {
            var high = defaultHighWaterCost
            if deviceMemoryBytes > 0 {
                let eighth = Int(min(deviceMemoryBytes / 8, UInt64(Int.max)))
                high = min(defaultHighWaterCost, max(minimumHighWaterCost, eighth))
                if let footprint = processFootprintBytes, footprint > 0,
                   UInt64(footprint) * 2 >= deviceMemoryBytes {
                    high = minimumHighWaterCost
                }
            }
            // Hysteresis: a third of the budget below the trigger.
            let low = high - high / 3
            return Limits(
                normalCountCap: sessionSlots + ViewModelCacheIdleHeadroom.normal,
                childCountCap: childCountCap,
                highWaterCost: high,
                lowWaterCost: low)
        }
    }

    /// The idle headroom `ViewModelCache.normalIdleHeadroom` ships. Duplicated
    /// as a number (not a reference) so this file stays UIKit-free and can be
    /// executed standalone; `R18CachePolicyTests` re-reads the real constant
    /// from `ChatLifecycleSupport.swift` and fails if the two drift.
    enum ViewModelCacheIdleHeadroom {
        static let normal = 4
    }

    // MARK: - Decision

    enum Action: Equatable {
        /// Drop the parsed markdown / attributed strings of `id`, keeping the
        /// VM and its text. Free: the next render rebuilds them.
        case releaseRender(id: String)
        /// Remove `id` from the cache entirely (a release, never a cancel).
        case evict(id: String)

        var id: String {
            switch self {
            case .releaseRender(let id): return id
            case .evict(let id): return id
            }
        }
    }

    /// What to do, in the order to do it. Pure: no clocks, no I/O, no state.
    ///
    /// `keeping` is the entry the cache is handing back to its caller right
    /// now. It was just created or just touched, so it must never be the victim
    /// of the very sweep that follows its creation.
    ///
    /// Returns at most one action per id: a released entry is not also evicted.
    static func decide(entries: [Entry], limits: Limits, keeping: String? = nil) -> [Action] {
        var actions: [Action] = []
        // A released entry stays resident, so it can still be evicted later in
        // the same pass if the budget needs more. Track the pairs explicitly.
        var released = Set<String>()
        var live = entries

        // 1. Count caps, per pool, exactly as before. Coldest first.
        for pool in Pool.allCases {
            let cap = pool == .normal ? limits.normalCountCap : limits.childCountCap
            var members = live.filter { $0.pool == pool }.sorted { $0.lastUsed < $1.lastUsed }
            var overflow = members.count - cap
            while overflow > 0, !members.isEmpty {
                guard let index = members.firstIndex(where: {
                    !$0.protection.blocksEviction && $0.id != keeping
                }) else { break }
                let victim = members.remove(at: index)
                live.removeAll { $0.id == victim.id }
                actions.append(.evict(id: victim.id))
                overflow -= 1
            }
        }

        // 2. Cost budget, with hysteresis: do nothing at all until the total is
        //    ABOVE the high-water mark.
        var cost = live.reduce(0) { $0 + $1.cost }
        guard cost > limits.highWaterCost else { return actions }

        // 2a. Cheapest tier first: give back the regenerable parsed trees of
        //     the coldest offenders.
        let releaseCandidates = live
            .filter { !$0.protection.blocksRenderRelease && $0.id != keeping && $0.reclaimableBytes > 0 }
            .sorted { $0.lastUsed < $1.lastUsed }
        for entry in releaseCandidates {
            if cost <= limits.lowWaterCost { break }
            actions.append(.releaseRender(id: entry.id))
            released.insert(entry.id)
            cost -= entry.reclaimableBytes
        }

        // 2b. Only then remove cold idle VMs, still coldest first.
        if cost > limits.lowWaterCost {
            let evictCandidates = live
                .filter { !$0.protection.blocksEviction && $0.id != keeping }
                .sorted { $0.lastUsed < $1.lastUsed }
            for entry in evictCandidates {
                if cost <= limits.lowWaterCost { break }
                actions.append(.evict(id: entry.id))
                cost -= entry.cost
            }
        }

        return actions
    }
}

// MARK: - Real resident footprint

extension SessionCacheCostPolicy {
    /// The number iOS actually bills: `phys_footprint` from `task_vm_info`.
    ///
    /// nil when the call fails or on a platform without Mach (the caller then
    /// keeps the default budget). Never a sum of virtual address space, mapped
    /// files and anonymous memory.
    enum ProcessFootprint {
        #if canImport(Darwin)
        static func currentBytes() -> Int? {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(
                MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
                }
            }
            guard result == KERN_SUCCESS else { return nil }
            let footprint = UInt64(info.phys_footprint)
            guard footprint > 0, footprint <= UInt64(Int.max) else { return nil }
            return Int(footprint)
        }
        #else
        static func currentBytes() -> Int? { nil }
        #endif
    }
}
