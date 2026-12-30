import XCTest
@testable import Minis

// R20 S08 / S09 / U8 — real Foundation/XCTest checks on the shipping policy
// types. Compile the production files directly; do not copy them into tests.
// These tests are iOS-XCTest compatible and also run in a Foundation-only host
// provided by the R20Interaction harness. No UIKit/WebKit/audio claim is made.

final class R20InteractionTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 100_000)
    private func t(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    // MARK: S08 BrowserLeasePolicy

    func testDefaultAndNearestDeadline() {
        let p = BrowserLeasePolicy(capacity: 4)
        XCTAssertEqual(p.idleTimeout, 900)
        XCTAssertEqual(p.postActionGrace, 15)
        let a = p.registerTab(poolID: "a", tabID: 0, generation: 1, at: t0)!
        let b = p.registerTab(poolID: "b", tabID: 0, generation: 1, at: t(30))!
        XCTAssertEqual(p.nextIdleDeadline(at: t0), t(900))
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(p.nextIdleDeadline(at: t(60)), t(900))
        XCTAssertNil(BrowserLeasePolicy.validTimeout(.nan))
        XCTAssertNil(BrowserLeasePolicy.validTimeout(.infinity))
        XCTAssertNil(BrowserLeasePolicy.validTimeout(0))
        XCTAssertNil(p.registerTab(poolID: "", tabID: 0, generation: 1, at: t0))
    }

    func testManualElapsedClockAndGraceAfterAChangedIdleTTL() {
        let clock = BrowserLeaseClock(now: { self.t(62) }, sleep: { _ in })
        let p = BrowserLeasePolicy(capacity: 1, idleTimeout: 60, postActionGrace: 90, now: t0)
        _ = p.registerTab(poolID: "clock", tabID: 0, generation: 1, at: t0)
        XCTAssertEqual(p.acquire(poolID: "clock", tabID: 0, generation: 1, role: .executing, at: t(1)), .unavailable)
        p.advanceClock(to: t(1))
        guard case .granted(let action) = p.acquire(poolID: "clock", tabID: 0, generation: 1, role: .executing, at: t(1)) else { return XCTFail() }
        p.advanceClock(to: t(2))
        _ = p.release(action, at: t(2))
        XCTAssertEqual(clock.now(), t(62))
        XCTAssertEqual(p.nextMaintenanceDeadline(at: clock.now()), t(92), "grace must suppress a useless early TTL wakeup")
        XCTAssertEqual(clock.delayNanoseconds(until: t(92), from: clock.now()), 30_000_000_000)
        XCTAssertTrue(p.idleCandidates(at: t(91)).isEmpty)
        XCTAssertEqual(p.expireIfDue(poolID: "clock", tabID: 0, generation: 1, at: t(92)),
                       .expired(.init(tab: .init(poolID: "clock", tabID: 0, generation: 1), dueAt: t(92), reason: .idleTTL)))
    }

    func testAThenBLongOverGraceNeitherProtectsEarlyNorLosesProtection() {
        let p = BrowserLeasePolicy(capacity: 2, idleTimeout: 60, postActionGrace: 15)
        let key = p.registerTab(poolID: "pool", tabID: 0, generation: 1, at: t0)!
        let a = p.acquire(poolID: "pool", tabID: 0, generation: 1, role: .waiting, at: t0)
        guard case .granted(let aw) = a else { return XCTFail("A should run") }
        XCTAssertTrue(p.isAgentInUse(poolID: "pool", tabID: 0, generation: 1, at: t0))
        XCTAssertEqual(p.promoteToExecuting(aw, at: t(1))?.role, .executing)
        let b = p.acquire(poolID: "pool", tabID: 0, generation: 1, role: .waiting, at: t(2))
        guard case .granted(let bw) = b else { return XCTFail("B should wait") }
        XCTAssertEqual(p.release(aw, at: t(3)), .released(graceUntil: nil))
        XCTAssertNil(p.graceDeadline(poolID: "pool", tabID: 0, generation: 1))
        XCTAssertTrue(p.isAgentInUse(poolID: "pool", tabID: 0, generation: 1, at: t(20)))
        XCTAssertEqual(p.expireIfDue(poolID: "pool", tabID: 0, generation: 1, at: t(80)), .protected)
        XCTAssertEqual(p.promoteToExecuting(bw, at: t(20))?.role, .executing)
        XCTAssertTrue(p.isAgentInUse(poolID: "pool", tabID: 0, generation: 1, at: t(50)))
        let running = p.promoteToExecuting(aw, at: t(0))
        XCTAssertNil(running, "An old token cannot promote again")
        // Release the promoted token through a release alias kept from acquire.
        let bNow = p.acquire(poolID: "pool", tabID: 0, generation: 1, role: .waiting, at: t(50))
        guard case .granted = bNow else { return XCTFail("queue should accept another limit") }
        // end B through its waiting token alias; promote's returned identity is
        // also tested explicitly below, without depending on mutable role replay.
        _ = p.release(bw, at: t(60))
        XCTAssertTrue(p.isAgentInUse(poolID: "pool", tabID: 0, generation: 1, at: t(75)))
        XCTAssertEqual(p.expireIfDue(poolID: "pool", tabID: 0, generation: 1, at: t(900)), .protected)
        XCTAssertNil(p.registerTab(poolID: "pool", tabID: 0, generation: 1, at: t(1)), "tab identity unique")
        XCTAssertTrue(p.contains(key))
    }

    func testCompletedFinalActionArmsGraceThenTTLExactlyAtBoundary() {
        let p = BrowserLeasePolicy(capacity: 2, idleTimeout: 60, postActionGrace: 15)
        _ = p.registerTab(poolID: "pool", tabID: 3, generation: 7, at: t0)
        guard case .granted(let w) = p.acquire(poolID: "pool", tabID: 3, generation: 7, role: .waiting, at: t0),
              let executing = p.promoteToExecuting(w, at: t(1)) else { return XCTFail("lease failed") }
        XCTAssertEqual(p.release(executing, at: t(10)), .released(graceUntil: t(25)))
        XCTAssertTrue(p.isProtected(poolID: "pool", tabID: 3, generation: 7, at: t(24)))
        XCTAssertEqual(p.expireIfDue(poolID: "pool", tabID: 3, generation: 7, at: t(24)), .protected)
        XCTAssertEqual(p.expireIfDue(poolID: "pool", tabID: 3, generation: 7, at: t(25)), .notDue,
                       "grace expiry alone must not evict before the live idle TTL")
        XCTAssertEqual(p.expireIfDue(poolID: "pool", tabID: 3, generation: 7, at: t(69)), .notDue)
        XCTAssertEqual(p.expireIfDue(poolID: "pool", tabID: 3, generation: 7, at: t(70)),
                       .expired(.init(tab: .init(poolID: "pool", tabID: 3, generation: 7), dueAt: t(70), reason: .idleTTL)),
                       "the expiry is due at the idle deadline anchored to the completed action, not at callback time")
        XCTAssertEqual(p.expireIfDue(poolID: "pool", tabID: 3, generation: 7, at: t(75)), .stale)
    }

    func testDuplicateAndStaleCallbacksNeverReleaseNewHolder() {
        let p = BrowserLeasePolicy(capacity: 2, idleTimeout: 60, postActionGrace: 15)
        _ = p.registerTab(poolID: "pool", tabID: 0, generation: 1, at: t0)
        guard case .granted(let oldw) = p.acquire(poolID: "pool", tabID: 0, generation: 1, role: .waiting, at: t0),
              let old = p.promoteToExecuting(oldw, at: t(0)) else { return XCTFail() }
        XCTAssertEqual(p.release(old, at: t(2)), .released(graceUntil: t(17)))
        guard case .granted(let neww) = p.acquire(poolID: "pool", tabID: 0, generation: 1, role: .waiting, at: t(5)) else { return XCTFail() }
        XCTAssertEqual(p.release(old, at: t(6)), .invalidated)
        XCTAssertEqual(p.release(oldw, at: t(6)), .invalidated)
        XCTAssertEqual(p.activeRoles(poolID: "pool", tabID: 0, generation: 1), [.waiting],
                       "stale release callbacks leave the new holder untouched")
        XCTAssertTrue(p.isAgentInUse(poolID: "pool", tabID: 0, generation: 1, at: t(20)))
        _ = p.removeTab(poolID: "pool", tabID: 0, generation: 1)
        _ = p.registerTab(poolID: "pool", tabID: 0, generation: 2, at: t(20))
        guard case .granted(let replacement) = p.acquire(poolID: "pool", tabID: 0, generation: 2, role: .waiting, at: t(21)) else {
            return XCTFail("replacement generation should accept a holder")
        }
        XCTAssertEqual(p.release(old, at: t(21)), .noop)
        XCTAssertEqual(p.release(neww, at: t(21)), .noop)
        XCTAssertEqual(p.promoteToExecuting(neww, at: t(21)), nil)
        XCTAssertEqual(p.activeRoles(poolID: "pool", tabID: 0, generation: 2), [.waiting],
                       "old-generation callbacks cannot release the replacement holder")
        XCTAssertEqual(p.promoteToExecuting(replacement, at: t(21))?.role, .executing)
    }

    func testCancelledWaitingNeverExtendsGraceOrCanPromote() {
        let p = BrowserLeasePolicy(capacity: 2, idleTimeout: 60, postActionGrace: 15)
        _ = p.registerTab(poolID: "pool", tabID: 0, generation: 1, at: t0)
        guard case .granted(let aw) = p.acquire(poolID: "pool", tabID: 0, generation: 1, role: .waiting, at: t0),
              let a = p.promoteToExecuting(aw, at: t(1)),
              case .granted(let bw) = p.acquire(poolID: "pool", tabID: 0, generation: 1, role: .waiting, at: t(2)) else { return XCTFail() }
        XCTAssertEqual(p.release(aw, at: t(4)), .released(graceUntil: nil))
        XCTAssertNil(p.graceDeadline(poolID: "pool", tabID: 0, generation: 1),
                     "executing work completed at t4 keeps its grace private while the waiter is live")
        XCTAssertEqual(p.release(bw, at: t(5)), .released(graceUntil: t(19)),
                       "cancelling the last waiter hands off the original t4 grace; it is not extended to t5 + 15")
        XCTAssertEqual(p.graceDeadline(poolID: "pool", tabID: 0, generation: 1), t(19))
        XCTAssertNil(p.promoteToExecuting(bw, at: t(6)))
        XCTAssertEqual(p.release(a, at: t(10)), .invalidated, "a released alias cannot release the same generation twice")
        XCTAssertEqual(p.release(a, at: t(11)), .invalidated)
        XCTAssertEqual(p.graceDeadline(poolID: "pool", tabID: 0, generation: 1), t(19),
                       "stale callbacks neither extend nor clear the original grace")
        XCTAssertTrue(p.isProtected(poolID: "pool", tabID: 0, generation: 1, at: t(18)))
        XCTAssertFalse(p.isAgentInUse(poolID: "pool", tabID: 0, generation: 1, at: t(19)))
    }

    func testTtlChangeReanchorAndPausedBackgroundResumesOnlyEligibleTabs() {
        let p = BrowserLeasePolicy(capacity: 4)
        _ = p.registerTab(poolID: "a", tabID: 0, generation: 1, at: t0)
        _ = p.registerTab(poolID: "b", tabID: 0, generation: 1, at: t(10))
        XCTAssertFalse(p.setIdleTimeout(-1)); XCTAssertTrue(p.setIdleTimeout(300))
        XCTAssertEqual(p.idleDeadline(poolID: "a", tabID: 0, generation: 1), t(300))
        XCTAssertEqual(p.idleDeadline(poolID: "b", tabID: 0, generation: 1), t(310))
        XCTAssertEqual(p.nextMaintenanceDeadline(at: t(10)), t(300))
        p.pauseMaintenance()
        XCTAssertNil(p.nextMaintenanceDeadline(at: t(50)))
        XCTAssertNil(p.nextMaintenanceDeadline(at: t(500)))
        XCTAssertTrue(p.idleCandidates(at: t(50)).isEmpty)
        XCTAssertTrue(p.resumeMaintenance(at: t(50)).isEmpty,
                      "foreground resumes only still-eligible tabs; a live TTL is not evicted early")
        p.pauseMaintenance()
        XCTAssertEqual(p.idleCandidates(at: t(500)).map(\.tab.poolID), ["a", "b"],
                       "pause suppresses maintenance wakeups; the pure candidate query still reports due tabs")
        XCTAssertEqual(p.resumeMaintenance(at: t(500)).map(\.tab.poolID), ["a", "b"],
                       "every tab still eligible at foreground is reported, not just the first")
        XCTAssertEqual(p.expireIfDue(poolID: "a", tabID: 0, generation: 1, at: t(500)), .expired(.init(tab: .init(poolID: "a", tabID: 0, generation: 1), dueAt: t(300), reason: .idleTTL)))
        XCTAssertEqual(p.expireIfDue(poolID: "b", tabID: 0, generation: 1, at: t(500)), .expired(.init(tab: .init(poolID: "b", tabID: 0, generation: 1), dueAt: t(310), reason: .idleTTL)))
        XCTAssertTrue(p.idleCandidates(at: t(500)).isEmpty)
        XCTAssertNil(p.nextMaintenanceDeadline(at: t(500)))
    }

    func testVisibilityTakeoverTransferAndMemoryWarningAreProtected() {
        let p = BrowserLeasePolicy(capacity: 4, idleTimeout: 60, postActionGrace: 15)
        _ = p.registerTab(poolID: "read", tabID: 0, generation: 1, at: t0)
        _ = p.registerTab(poolID: "take", tabID: 0, generation: 1, at: t0)
        _ = p.registerTab(poolID: "move", tabID: 0, generation: 1, at: t0)
        _ = p.registerTab(poolID: "idle", tabID: 0, generation: 1, at: t0)
        guard case .granted(let vis) = p.acquire(poolID: "read", tabID: 0, generation: 1, role: .visible, at: t0),
              case .granted(let take) = p.acquire(poolID: "take", tabID: 0, generation: 1, role: .userTakeover, at: t0),
              case .granted(let tr) = p.acquire(poolID: "move", tabID: 0, generation: 1, role: .transfer, at: t0) else { return XCTFail() }
        XCTAssertEqual(p.memoryPressureCandidates(at: t(200)).map(\.tab.poolID), ["idle"])
        XCTAssertEqual(p.expireIfDue(poolID: "read", tabID: 0, generation: 1, at: t(200), reason: .memoryPressure), .protected)
        XCTAssertEqual(p.expireIfDue(poolID: "take", tabID: 0, generation: 1, at: t(200), reason: .memoryPressure), .protected)
        XCTAssertEqual(p.expireIfDue(poolID: "move", tabID: 0, generation: 1, at: t(200), reason: .memoryPressure), .protected)
        XCTAssertEqual(p.acquire(poolID: "take", tabID: 0, generation: 1, role: .waiting, at: t(200)), .busy(retryAfter: 1))
        XCTAssertEqual(p.release(vis, at: t(201)), .released(graceUntil: nil))
        XCTAssertEqual(p.release(take, at: t(202)), .released(graceUntil: nil))
        XCTAssertEqual(p.release(tr, at: t(203)), .released(graceUntil: t(218)))
        XCTAssertEqual(p.graceDeadline(poolID: "move", tabID: 0, generation: 1), t(218))
        XCTAssertEqual(p.nextMaintenanceDeadline(at: t(203)), t(203),
                       "an already eligible idle tab makes maintenance due now; transfer grace remains at t218")
        XCTAssertEqual(p.expireIfDue(poolID: "move", tabID: 0, generation: 1, at: t(218), reason: .memoryPressure),
                       .expired(.init(tab: .init(poolID: "move", tabID: 0, generation: 1), dueAt: t(263), reason: .memoryPressure)))
    }

    func testViewRotationKeepsRolesAndRejectsOldGeneration() {
        let p = BrowserLeasePolicy(capacity: 2, idleTimeout: 120, postActionGrace: 15)
        let original = p.registerTab(poolID: "a", tabID: 0, generation: 1, at: t0)!
        guard case .granted(let w) = p.acquire(poolID: "a", tabID: 0, generation: 1, role: .waiting, at: t0) else { return XCTFail() }
        let view2 = p.rotateView(poolID: "a", tabID: 0, at: t(1))!
        XCTAssertEqual(view2.generation, 2)
        XCTAssertTrue(p.isAgentInUse(poolID: "a", tabID: 0, generation: 2, at: t(2)))
        XCTAssertFalse(p.contains(original))
        XCTAssertNil(p.promoteToExecuting(BrowserLeaseToken(id: w.id, tab: original, role: .executing), at: t(2)))
        XCTAssertEqual(p.promoteToExecuting(w, at: t(2))?.role, .executing)
        XCTAssertEqual(p.release(w, at: t(3)), .released(graceUntil: t(18)))
        XCTAssertEqual(p.release(w, at: t(4)), .noop)
        XCTAssertEqual(p.expireIfDue(poolID: "a", tabID: 0, generation: 1, at: t(200), reason: .memoryPressure), .stale)
        XCTAssertTrue(p.contains(view2))
    }

    func testCapacityNeverEvictsBusyOrGraceAndVictimsAreStrictlyOtherPools() {
        let p = BrowserLeasePolicy(capacity: 2, idleTimeout: 60, postActionGrace: 15)
        p.registerTab(poolID: "own", tabID: 0, generation: 1, at: t0)
        p.registerTab(poolID: "sib", tabID: 0, generation: 1, at: t0)
        XCTAssertEqual(p.evictionVictim(for: "own", at: t(10))?.tab.poolID, "sib",
                       "an idle tab from another pool is eligible")
        XCTAssertEqual(p.evictionVictim(for: "sib", at: t(10))?.tab.poolID, "own",
                       "the requester's own idle tab is never a victim for that requester")
        guard case .granted(let w) = p.acquire(poolID: "sib", tabID: 0, generation: 1, role: .waiting, at: t(1)),
              let ex = p.promoteToExecuting(w, at: t(2)) else { return XCTFail() }
        XCTAssertNil(p.evictionVictim(for: "own", at: t(90)), "executing tab is never evicted for capacity")
        _ = p.release(ex, at: t(5))
        XCTAssertEqual(p.graceDeadline(poolID: "sib", tabID: 0, generation: 1), t(20))
        XCTAssertNil(p.evictionVictim(for: "own", at: t(10)),
                     "grace is explicit handoff protection; the idle sibling is not a capacity victim")
        p.setIdleTimeout(300)
        XCTAssertNil(p.evictionVictim(for: "own", at: t(10)))
        XCTAssertEqual(p.evictionVictim(for: "own", at: t(20))?.tab.poolID, "sib",
                       "the exact grace boundary makes the other pool's idle tab eligible")
        XCTAssertFalse(p.registerTab(poolID: "third", tabID: 0, generation: 1, at: t(20)) != nil)
        XCTAssertEqual(p.evictionVictim(for: "none", at: t(20))?.tab.poolID, "own")
    }

    // MARK: S09 BrowserPrivacyPolicy

    func testPrivateDomainCapturesHandleAndDeniesExternalSinks() {
        let handle = SessionHandle(domain: .ephemeral, id: "private-1", generation: 3)
        let mode = BrowserPrivacyPolicy.mode(for: handle)
        XCTAssertTrue(mode.isEphemeral)
        XCTAssertEqual(mode.handle, handle)
        XCTAssertFalse(BrowserPrivacyPolicy.mode(for: nil).isEphemeral)
        XCTAssertTrue(BrowserPrivacyPolicy.allows(mode, revoked: false, expired: false, generationCurrent: true, nativeIsolation: .ephemeralNonPersistent))
        XCTAssertFalse(BrowserPrivacyPolicy.allows(mode, revoked: true, expired: false, generationCurrent: true, nativeIsolation: .ephemeralNonPersistent))
        XCTAssertFalse(BrowserPrivacyPolicy.allows(mode, revoked: false, expired: true, generationCurrent: true, nativeIsolation: .ephemeralNonPersistent))
        XCTAssertFalse(BrowserPrivacyPolicy.allows(mode, revoked: false, expired: false, generationCurrent: false, nativeIsolation: .ephemeralNonPersistent))
        XCTAssertFalse(BrowserPrivacyPolicy.allows(mode, revoked: false, expired: false, generationCurrent: true, nativeIsolation: .ordinaryDefault))
        for action in [BrowserPrivacyAction.getCookies, .screenshot, .fetch, .download, .history, .cookieBackup, .urlRestore, .diagnostics, .sessionNotice] {
            XCTAssertFalse(BrowserPrivacyPolicy.allows(action, mode: mode), "private must deny \(action)")
        }
        for action in [BrowserPrivacyAction.navigate, .read, .executeJS, .setCookies, .windowOpen, .rebuild] {
            XCTAssertTrue(BrowserPrivacyPolicy.allows(action, mode: mode), "private web action \(action)")
        }
        XCTAssertFalse(BrowserPrivacyPolicy.canPersistOrRestoreURL(mode))
        XCTAssertFalse(BrowserPrivacyPolicy.canWriteDiagnostics(mode))
        let ordinary = BrowserPrivacyPolicy.mode(for: SessionHandle(id: "normal"))
        XCTAssertTrue(ordinary.isOrdinary)
        XCTAssertTrue(BrowserPrivacyPolicy.allows(.getCookies, mode: ordinary))
        XCTAssertTrue(BrowserPrivacyPolicy.canPersistOrRestoreURL(ordinary))
        XCTAssertTrue(BrowserPrivacyPolicy.canUseSharedCookieBackup(ordinary))
        XCTAssertTrue(BrowserPrivacyPolicy.canReturnURLToCaller(ordinary))
    }

    func testBrowserTrustRequiresCurrentHandleAndCorrectPrivateRoot() {
        let ordinary = BrowserPrivacyPolicy.mode(for: SessionHandle(id: "loaded"))
        let ephemeral = BrowserPrivacyPolicy.mode(for: SessionHandle(domain: .ephemeral, id: "leased"))
        XCTAssertTrue(BrowserPrivacyPolicy.trusted(ordinary, leaseCurrent: true, exactEphemeralRoot: false, ordinarySessionLoaded: true))
        XCTAssertFalse(BrowserPrivacyPolicy.trusted(ordinary, leaseCurrent: true, exactEphemeralRoot: true, ordinarySessionLoaded: true))
        XCTAssertTrue(BrowserPrivacyPolicy.trusted(ephemeral, leaseCurrent: true, exactEphemeralRoot: true, ordinarySessionLoaded: false))
        XCTAssertFalse(BrowserPrivacyPolicy.trusted(ephemeral, leaseCurrent: true, exactEphemeralRoot: false, ordinarySessionLoaded: false))
        XCTAssertFalse(BrowserPrivacyPolicy.trusted(ordinary, leaseCurrent: false, exactEphemeralRoot: false, ordinarySessionLoaded: true))
        XCTAssertFalse(BrowserPrivacyPolicy.trusted(.denied, leaseCurrent: true, exactEphemeralRoot: false, ordinarySessionLoaded: false))
    }

    func testLogSanitizerLeaksNeitherURLNorSecretErrors() {
        let secret = "https://user:pass@example.invalid/path?private=sentinel#token"
        XCTAssertEqual(BrowserLogSanitizer.urlBytes(secret), secret.utf8.count)
        XCTAssertEqual(BrowserLogSanitizer.error(NSError(domain: "Network", code: 42, userInfo: [NSLocalizedDescriptionKey: secret])), "domain=other code=42",
                       "unknown domains use a generic label and never echo caller text")
        let secretDomain = BrowserLogSanitizer.error(NSError(domain: secret, code: 1, userInfo: [NSLocalizedDescriptionKey: secret]))
        XCTAssertEqual(secretDomain, "domain=other code=1")
        XCTAssertFalse(secretDomain.contains("sentinel"))
        XCTAssertFalse(secretDomain.contains("example.invalid"))
        XCTAssertFalse(secretDomain.contains("pass"))
        XCTAssertEqual(BrowserLogSanitizer.error(NSError(domain: NSCocoaErrorDomain, code: 260, userInfo: [:])), "domain=cocoa code=260")
        XCTAssertEqual(BrowserLogSanitizer.error(NSError(domain: NSPOSIXErrorDomain, code: 2, userInfo: [:])), "domain=posix code=2")
        XCTAssertEqual(BrowserLogSanitizer.error(NSError(domain: NSOSStatusErrorDomain, code: -128, userInfo: [:])), "domain=osstatus code=-128")
        XCTAssertEqual(BrowserLogSanitizer.error(NSError(domain: NSURLErrorDomain, code: -1009, userInfo: [NSLocalizedDescriptionKey: secret])), "domain=url code=-1009",
                       "even a known system domain emits only its fixed label, numeric code and no userInfo")
        XCTAssertTrue(BrowserLogSanitizer.isWebScheme("https://example.test/"))
        XCTAssertFalse(BrowserLogSanitizer.isWebScheme("file:///private/tmp/secret"))
    }

    // MARK: U8 VoicePress / VoiceTranscriptionLedger / VoiceStartIntent

    private let centre = VoicePoint(x: 17, y: 17)
    private let startingPoint = VoicePoint(x: 24, y: 17)

    func testOnlyButtonOriginatedShortTouchActivates() {
        var g = VoicePressGesture()
        XCTAssertNotNil(g.began(fromButton: true, location: startingPoint, origin: centre, at: 10))
        XCTAssertEqual(g.ended(at: startingPoint, time: 10.2), .activate)
        XCTAssertNil(g.began(fromButton: false, location: startingPoint, origin: centre, at: 30),
                     "a press that did not originate from the button is rejected")
        XCTAssertFalse(g.isPressing)
        XCTAssertEqual(g.ended(at: startingPoint, time: 30.2), .rejected(.wrongOwner))
    }

    func testLongPressMoveOutAndReturnAndStaleEndDoNotActivate() {
        var hold = VoicePressGesture()
        _ = hold.began(fromButton: true, location: startingPoint, origin: centre, at: 10)
        XCTAssertTrue(hold.changed(to: startingPoint, at: 10.3))
        XCTAssertFalse(hold.changed(to: startingPoint, at: 10.9))
        XCTAssertEqual(hold.ended(at: startingPoint, time: 10.91), .rejected(.longPress))
        var move = VoicePressGesture()
        _ = move.began(fromButton: true, location: startingPoint, origin: centre, at: 10)
        XCTAssertFalse(move.changed(to: VoicePoint(x: 32, y: 17), at: 10.1),
                       "travel beyond maxTravel cancels even while still inside the hit target")
        XCTAssertFalse(move.changed(to: startingPoint, at: 10.2))
        XCTAssertFalse(move.isPressing)
        XCTAssertEqual(move.ended(at: startingPoint, time: 10.21), .rejected(.movedDuringPress))
        var leaveReturn = VoicePressGesture()
        _ = leaveReturn.began(fromButton: true, location: startingPoint, origin: centre, at: 10)
        _ = leaveReturn.changed(to: VoicePoint(x: 80, y: 80), at: 10.1)
        XCTAssertFalse(leaveReturn.changed(to: startingPoint, at: 10.11))
        XCTAssertEqual(leaveReturn.ended(at: startingPoint, time: 10.2), .rejected(.leftTarget),
                       "return cannot revive cancelled press")
    }

    func testCancellationAndReentryNeverResurrectPress() {
        var g = VoicePressGesture()
        _ = g.began(fromButton: true, location: startingPoint, origin: centre, at: 10)
        g.systemCancelled(.leftForeground)
        XCTAssertNotEqual(g.ended(at: startingPoint, time: 10.1), .activate)
        var editor = VoicePressGesture()
        _ = editor.began(fromButton: true, location: startingPoint, origin: centre, at: 10)
        editor.systemCancelled(.editorBecameActive)
        XCTAssertNotEqual(editor.ended(at: startingPoint, time: 10.2), .activate)
        var second = VoicePressGesture()
        _ = second.began(fromButton: true, location: startingPoint, origin: centre, at: 10)
        _ = second.began(fromButton: true, location: startingPoint, origin: centre, at: 11)
        XCTAssertEqual(second.ended(at: startingPoint, time: 11.1), .activate)
        XCTAssertNotEqual(second.ended(at: startingPoint, time: 11.2), .activate)
    }

    func testMicContactUsesOneStartTimeEvenWhenLaterGestureSamplesAreFresh() {
        var press = VoicePressGesture()
        XCTAssertNotNil(press.began(fromButton: true, location: startingPoint, origin: centre, at: 10))
        XCTAssertTrue(press.changed(to: startingPoint, at: 10.79))
        XCTAssertFalse(press.changed(to: startingPoint, at: 10.81))
        XCTAssertEqual(press.ended(at: startingPoint, time: 10.82), .rejected(.longPress))
        XCTAssertNil(press.contactID)
        XCTAssertNotNil(press.began(fromButton: true, location: startingPoint, origin: centre, at: 11))
        press.resetContact()
        XCTAssertFalse(press.isPressing)
        XCTAssertNotNil(press.began(fromButton: true, location: startingPoint, origin: centre, at: 12), "system reset permits a later independent tap")
    }

    func testTouchTargetIs44InsideTextAndDoesNotUseZeroDistanceTap() {
        let p = VoicePressPolicy()
        XCTAssertEqual(p.diameter, 34)
        XCTAssertEqual(p.hitDiameter, 44)
        XCTAssertGreaterThanOrEqual(p.requiredComposerSpace, 50)
        XCTAssertTrue(VoicePressPolicy.hitOrigin(VoicePoint(x: 0, y: 22), policy: p))
        XCTAssertTrue(VoicePressPolicy.hitOrigin(VoicePoint(x: 42, y: 22), policy: p))
        XCTAssertFalse(VoicePressPolicy.hitOrigin(VoicePoint(x: -2, y: 22), policy: p))
        XCTAssertFalse(VoicePressPolicy.hitOrigin(VoicePoint(x: 22, y: 46), policy: p))
    }

    func testOldTranscriptionCannotFinishNewOrDecrementInFlight() {
        var ledger = VoiceTranscriptionLedger()
        let a = ledger.register()
        ledger.invalidate()
        let b = ledger.register()
        XCTAssertEqual(ledger.inFlight.count, 1)
        XCTAssertFalse(ledger.acceptsResult(a)); XCTAssertFalse(ledger.finish(a))
        XCTAssertEqual(ledger.inFlight.count, 1)
        XCTAssertTrue(ledger.finish(b)); XCTAssertEqual(ledger.inFlight.count, 0)
        XCTAssertFalse(ledger.acceptsResult(b))
    }

    func testStartIntentRejectsLatePermissionAndDuplicateLaunch() {
        var intent = VoiceStartIntent()
        guard let first = intent.begin() else { return XCTFail("first launch should begin") }
        XCTAssertNil(intent.begin(), "duplicate tap while a launch is pending is ignored")
        XCTAssertTrue(intent.isCurrent(first))
        intent.cancel()
        guard let second = intent.begin() else { return XCTFail("a new explicit tap after cancel should begin") }
        XCTAssertNotEqual(second, first)
        XCTAssertFalse(intent.isCurrent(first), "a cancelled launch is stale")
        XCTAssertFalse(intent.consume(first), "late permission from a cancelled launch cannot consume the new request")
        XCTAssertTrue(intent.isCurrent(second), "a stale callback must not clear the active request")
        XCTAssertTrue(intent.consume(second))
        XCTAssertFalse(intent.consume(second), "one accepted launch can start only once")
        XCTAssertFalse(intent.isCurrent(second), "a consumed request is no longer active")
        guard let third = intent.begin() else { return XCTFail("after a consumed launch, a new explicit tap should begin a fresh request") }
        XCTAssertNotEqual(third, second)
        XCTAssertNotEqual(third, first)
        XCTAssertFalse(intent.consume(first))
        XCTAssertFalse(intent.consume(second), "an earlier launch cannot consume its replacement")
        XCTAssertTrue(intent.isCurrent(third), "stale results leave the fresh launch pending")
        XCTAssertNil(intent.begin(), "the fresh launch is still pending, so a duplicate tap is ignored")
        intent.cancel()
        XCTAssertFalse(intent.consume(third), "cancel invalidates the pending permission result")
        XCTAssertFalse(intent.isCurrent(third))
        guard let fourth = intent.begin() else { return XCTFail("a new explicit tap after cancel should begin again") }
        XCTAssertNotEqual(fourth, third)
        XCTAssertFalse(intent.consume(third), "the cancelled launch cannot consume the next request")
        XCTAssertTrue(intent.isCurrent(fourth))
        XCTAssertTrue(intent.consume(fourth))
        XCTAssertFalse(intent.consume(fourth))
        XCTAssertEqual(VoiceBackgroundPolicy.action(hasPendingStart: true, isRecording: false), .cancelPendingStart)
        XCTAssertEqual(VoiceBackgroundPolicy.action(hasPendingStart: false, isRecording: true), .stopCapture)
        XCTAssertEqual(VoiceBackgroundPolicy.action(hasPendingStart: false, isRecording: false), .none)
    }
}

private extension BrowserExpiryResult {
    var isExpired: Bool {
        if case .expired = self { return true }
        return false
    }
}
