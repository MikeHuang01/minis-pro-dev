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
        XCTAssertEqual(p.expireIfDue(poolID: "pool", tabID: 3, generation: 7, at: t(75)), .expired(.init(tab: .init(poolID: "pool", tabID: 3, generation: 7), dueAt: t(75), reason: .idleTTL)))
        XCTAssertEqual(p.expireIfDue(poolID: "pool", tabID: 3, generation: 7, at: t(75)), .stale)
    }

    func testDuplicateAndStaleCallbacksNeverReleaseNewHolder() {
        let p = BrowserLeasePolicy(capacity: 2, idleTimeout: 60, postActionGrace: 15)
        _ = p.registerTab(poolID: "pool", tabID: 0, generation: 1, at: t0)
        guard case .granted(let oldw) = p.acquire(poolID: "pool", tabID: 0, generation: 1, role: .waiting, at: t0),
              let old = p.promoteToExecuting(oldw, at: t(0)) else { return XCTFail() }
        XCTAssertEqual(p.release(old, at: t(2)), .released(graceUntil: t(17)))
        guard case .granted(let neww) = p.acquire(poolID: "pool", tabID: 0, generation: 1, role: .waiting, at: t(5)) else { return XCTFail() }
        XCTAssertEqual(p.release(old, at: t(6)), .noop)
        XCTAssertEqual(p.release(oldw, at: t(6)), .noop)
        XCTAssertTrue(p.isAgentInUse(poolID: "pool", tabID: 0, generation: 1, at: t(20)))
        _ = p.removeTab(poolID: "pool", tabID: 0, generation: 1)
        _ = p.registerTab(poolID: "pool", tabID: 0, generation: 2, at: t(20))
        XCTAssertEqual(p.release(old, at: t(21)), .invalidated)
        XCTAssertEqual(p.release(neww, at: t(21)), .invalidated)
        XCTAssertEqual(p.promoteToExecuting(neww, at: t(21)), nil)
    }

    func testCancelledWaitingNeverExtendsGraceOrCanPromote() {
        let p = BrowserLeasePolicy(capacity: 2, idleTimeout: 60, postActionGrace: 15)
        _ = p.registerTab(poolID: "pool", tabID: 0, generation: 1, at: t0)
        guard case .granted(let aw) = p.acquire(poolID: "pool", tabID: 0, generation: 1, role: .waiting, at: t0),
              let a = p.promoteToExecuting(aw, at: t(1)),
              case .granted(let bw) = p.acquire(poolID: "pool", tabID: 0, generation: 1, role: .waiting, at: t(2)) else { return XCTFail() }
        XCTAssertEqual(p.release(aw, at: t(4)), .released(graceUntil: nil))
        XCTAssertEqual(p.release(bw, at: t(5)), .released(graceUntil: nil))
        XCTAssertEqual(p.graceDeadline(poolID: "pool", tabID: 0, generation: 1), t(19))
        XCTAssertNil(p.promoteToExecuting(bw, at: t(6)))
        XCTAssertEqual(p.release(a, at: t(10)), .released(graceUntil: t(25)))
        XCTAssertEqual(p.release(a, at: t(11)), .noop)
    }

    func testTtlChangeReanchorAndPausedBackgroundResumesOnce() {
        let p = BrowserLeasePolicy(capacity: 4)
        _ = p.registerTab(poolID: "a", tabID: 0, generation: 1, at: t0)
        _ = p.registerTab(poolID: "b", tabID: 0, generation: 1, at: t(10))
        XCTAssertFalse(p.setIdleTimeout(-1)); XCTAssertTrue(p.setIdleTimeout(300))
        XCTAssertEqual(p.idleDeadline(poolID: "a", tabID: 0, generation: 1), t(300))
        XCTAssertEqual(p.idleDeadline(poolID: "b", tabID: 0, generation: 1), t(310))
        XCTAssertEqual(p.nextMaintenanceDeadline(at: t(10)), t(300))
        p.pauseMaintenance()
        XCTAssertNil(p.nextMaintenanceDeadline(at: t(500)))
        XCTAssertTrue(p.idleCandidates(at: t(500)).isEmpty)
        XCTAssertEqual(p.resumeMaintenance(at: t(500)).count, 1)
        XCTAssertEqual(p.expireIfDue(poolID: "a", tabID: 0, generation: 1, at: t(500)), .expired(.init(tab: .init(poolID: "a", tabID: 0, generation: 1), dueAt: t(300), reason: .idleTTL)))
        XCTAssertEqual(p.expireIfDue(poolID: "b", tabID: 0, generation: 1, at: t(500)), .stale)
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
        XCTAssertEqual(p.nextMaintenanceDeadline(at: t(203)), t(218))
        XCTAssertEqual(p.expireIfDue(poolID: "move", tabID: 0, generation: 1, at: t(218), reason: .memoryPressure).isExpired, true)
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
        XCTAssertNil(p.evictionVictim(for: "own", at: t(10)), "same-pool idle tab not reaped for capacity")
        guard case .granted(let w) = p.acquire(poolID: "sib", tabID: 0, generation: 1, role: .waiting, at: t(1)),
              let ex = p.promoteToExecuting(w, at: t(2)) else { return XCTFail() }
        XCTAssertNil(p.evictionVictim(for: "own", at: t(90)))
        _ = p.release(ex, at: t(5))
        XCTAssertEqual(p.evictionVictim(for: "own", at: t(10))?.tab.poolID, "sib", "grace is explicit handoff protection")
        p.setIdleTimeout(300)
        XCTAssertNil(p.evictionVictim(for: "own", at: t(10)))
        XCTAssertNotNil(p.evictionVictim(for: "own", at: t(20)))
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

    func testLogSanitizerLeaksNeitherURLNorSecretErrors() {
        let secret = "https://user:pass@example.invalid/path?private=sentinel#token"
        XCTAssertEqual(BrowserLogSanitizer.urlBytes(secret), secret.utf8.count)
        XCTAssertEqual(BrowserLogSanitizer.error(NSError(domain: "Network", code: 42, userInfo: [NSLocalizedDescriptionKey: secret])), "domain=Network code=42")
        XCTAssertFalse(BrowserLogSanitizer.error(NSError(domain: secret, code: 1, userInfo: [:])).contains("sentinel"))
        XCTAssertTrue(BrowserLogSanitizer.isWebScheme("https://example.test/"))
        XCTAssertFalse(BrowserLogSanitizer.isWebScheme("file:///private/tmp/secret"))
    }

    // MARK: U8 VoicePress / VoiceTranscriptionLedger / VoiceStartIntent

    private let centre = VoicePoint(x: 17, y: 17)
    private let startingPoint = VoicePoint(x: 24, y: 17)
    private func sample(_ p: VoicePoint, at now: TimeInterval, from: TimeInterval = 10) -> VoicePressSample {
        .init(location: p, startedAt: from, now: now, origin: centre)
    }

    func testOnlyButtonOriginatedShortTouchActivates() {
        var g = VoicePressGesture()
        XCTAssertNotNil(g.began(fromButton: true, location: startingPoint, origin: centre, at: 10))
        XCTAssertEqual(g.ended(sample(startingPoint, at: 10.2)), .activate)
        XCTAssertNotNil(g.began(fromButton: false, location: startingPoint, origin: centre, at: 30))
        XCTAssertNotEqual(g.ended(sample(startingPoint, at: 30.2)), .activate)
    }

    func testLongPressMoveOutAndReturnAndStaleEndDoNotActivate() {
        var hold = VoicePressGesture()
        _ = hold.began(fromButton: true, location: startingPoint, origin: centre, at: 10)
        XCTAssertTrue(hold.changed(sample(startingPoint, at: 10.3)))
        XCTAssertFalse(hold.changed(sample(startingPoint, at: 10.9)))
        XCTAssertNotEqual(hold.ended(sample(startingPoint, at: 10.91)), .activate)
        var move = VoicePressGesture()
        _ = move.began(fromButton: true, location: startingPoint, origin: centre, at: 10)
        XCTAssertTrue(move.changed(sample(VoicePoint(x: 32, y: 17), at: 10.1)))
        XCTAssertFalse(move.changed(sample(startingPoint, at: 10.2)))
        XCTAssertFalse(move.isPressing)
        XCTAssertNotEqual(move.ended(sample(startingPoint, at: 10.21)), .activate)
        var leaveReturn = VoicePressGesture()
        _ = leaveReturn.began(fromButton: true, location: startingPoint, origin: centre, at: 10)
        _ = leaveReturn.changed(sample(VoicePoint(x: 80, y: 80), at: 10.1))
        XCTAssertFalse(leaveReturn.changed(sample(startingPoint, at: 10.11)))
        if case .rejected = leaveReturn.ended(sample(startingPoint, at: 10.2)) {} else { XCTFail("return cannot revive cancelled press") }
    }

    func testCancellationAndReentryNeverResurrectPress() {
        var g = VoicePressGesture()
        _ = g.began(fromButton: true, location: startingPoint, origin: centre, at: 10)
        g.systemCancelled(.leftForeground)
        XCTAssertNotEqual(g.ended(sample(startingPoint, at: 10.1)), .activate)
        var editor = VoicePressGesture()
        _ = editor.began(fromButton: true, location: startingPoint, origin: centre, at: 10)
        editor.systemCancelled(.editorBecameActive)
        XCTAssertNotEqual(editor.ended(sample(startingPoint, at: 10.2)), .activate)
        var second = VoicePressGesture()
        _ = second.began(fromButton: true, location: startingPoint, origin: centre, at: 10)
        _ = second.began(fromButton: true, location: startingPoint, origin: centre, at: 11)
        XCTAssertEqual(second.ended(sample(startingPoint, at: 11.1, from: 11)), .activate)
        XCTAssertNotEqual(second.ended(sample(startingPoint, at: 11.2, from: 11)), .activate)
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
        let first = intent.begin()!
        XCTAssertNil(intent.begin())
        intent.cancel()
        let second = intent.begin()!
        XCTAssertFalse(intent.consume(first))
        XCTAssertTrue(intent.isCurrent(second)); XCTAssertTrue(intent.consume(second))
        XCTAssertNil(intent.begin(), "consumed start cannot start twice until new explicit request")
        let third = intent.begin()!
        intent.cancel(); XCTAssertFalse(intent.consume(third))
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
