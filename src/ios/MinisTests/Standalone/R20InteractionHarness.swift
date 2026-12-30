#!/usr/bin/env swift
// Foundation-only executable harness for the same production files used by
// R20InteractionTests. Cross-platform (Swift 6 Linux): it compiles the policy
// files directly, not stubs or copied formulas. Run from this directory:
//     swiftc ../../../R20Core/SessionPrivacyContract.swift \
//       ../../../R20Interaction/BrowserLeasePolicy.swift \
//       ../../../R20Interaction/BrowserPrivacyPolicy.swift \
//       ../../../R20Interaction/VoiceInteractionPolicy.swift \
//       R20InteractionHarness.swift -o /tmp/r20interaction && /tmp/r20interaction
// The iOS XCTest target independently includes R20InteractionTests.swift.
import Foundation

var failures = 0
func check(_ name: String, _ passed: Bool) {
    if passed { print("PASS \(name)") }
    else { print("FAIL \(name)"); failures += 1 }
}
let base = Date(timeIntervalSinceReferenceDate: 100_000)
func at(_ sec: TimeInterval) -> Date { base.addingTimeInterval(sec) }

let manualClock = BrowserLeaseClock(now: { Date(timeIntervalSinceReferenceDate: 100_000) }, sleep: { _ in })
let overlap = BrowserLeasePolicy(idleTimeout: 60, postActionGrace: 90, now: manualClock.now())
overlap.registerTab(poolID: "overlap", tabID: 0, generation: 1, at: manualClock.now())
check("manual lease clock refuses stale operation timestamps", overlap.acquire(poolID: "overlap", tabID: 0, generation: 1, role: .executing, at: at(1)) == .unavailable)
overlap.advanceClock(to: at(1))
guard case .granted(let overlapAction) = overlap.acquire(poolID: "overlap", tabID: 0, generation: 1, role: .executing, at: at(1)) else { fatalError("overlap lease") }
overlap.advanceClock(to: at(2))
_ = overlap.release(overlapAction, at: at(2))
overlap.advanceClock(to: at(62))
check("clock schedules grace rather than spinning at an earlier TTL", overlap.nextMaintenanceDeadline(at: at(62)) == at(92) && manualClock.delayNanoseconds(until: at(92), from: at(62)) == 30_000_000_000)
overlap.advanceClock(to: at(91))
check("overlap stays protected before grace", overlap.idleCandidates(at: at(91)).isEmpty)
overlap.advanceClock(to: at(92))
check("overlap expires once on the exact grace boundary", overlap.expireIfDue(poolID: "overlap", tabID: 0, generation: 1, at: at(92)).isExpired)

let p = BrowserLeasePolicy(capacity: 3, idleTimeout: 60, postActionGrace: 15)
let key = p.registerTab(poolID: "main", tabID: 0, generation: 1, at: base)!
check("default grace and idle settings", BrowserLeasePolicy.defaultIdleTimeout == 900 && BrowserLeasePolicy.defaultPostActionGrace == 15)
check("reject invalid idle seconds", BrowserLeasePolicy.validTimeout(.nan) == nil && BrowserLeasePolicy.validTimeout(.infinity) == nil && BrowserLeasePolicy.validTimeout(59) == nil)
check("tab identity has pool and generation", key.generation == 1 && p.totalTabs == 1 && p.registerTab(poolID: "main", tabID: 0, generation: 1, at: base) == nil)
guard case .granted(let aw) = p.acquire(poolID: "main", tabID: 0, generation: 1, role: .waiting, at: base) else { fatalError("A refused") }
let a = p.promoteToExecuting(aw, at: at(1))!
guard case .granted(let bw) = p.acquire(poolID: "main", tabID: 0, generation: 1, role: .waiting, at: at(2)) else { fatalError("B refused") }
check("A executes with B waiting and no grace", p.release(a, at: at(4)) == .released(graceUntil: nil) && p.graceDeadline(poolID: "main", tabID: 0, generation: 1) == nil)
let b = p.promoteToExecuting(bw, at: at(30))!
check("B still protected past A grace at 70s", p.isAgentInUse(poolID: "main", tabID: 0, generation: 1, at: at(70)) && p.expireIfDue(poolID: "main", tabID: 0, generation: 1, at: at(70), reason: .memoryPressure) == .protected)
check("B has exactly one executing promotion", p.promoteToExecuting(bw, at: at(70)) == nil && a.role == .executing && b.role == .executing)
let releasedB = p.release(b, at: at(80))
check("grace starts after final action B finishes", releasedB == .released(graceUntil: at(95)) && p.isAgentInUse(poolID: "main", tabID: 0, generation: 1, at: at(94)))
check("same exact grace boundary is reclaimable under memory pressure", p.expireIfDue(poolID: "main", tabID: 0, generation: 1, at: at(95), reason: .memoryPressure) == .expired(.init(tab: key, dueAt: at(140), reason: .memoryPressure)))
check("double release or old callback cannot release or revive old tab", p.release(b, at: at(96)) == .invalidated && p.release(a, at: at(96)) == .invalidated && p.expireIfDue(poolID: "main", tabID: 0, generation: 1, at: at(95)) == .stale)

_ = p.registerTab(poolID: "main", tabID: 0, generation: 2, at: at(95))
guard case .granted(let oldw) = p.acquire(poolID: "main", tabID: 0, generation: 2, role: .waiting, at: at(95)),
      case .granted(let neww) = p.acquire(poolID: "main", tabID: 0, generation: 2, role: .waiting, at: at(95)) else { fatalError("waiters") }
check("cancel one waiter keeps other waiter protected, no grace", p.release(oldw, at: at(96)) == .released(graceUntil: nil) && p.graceDeadline(poolID: "main", tabID: 0, generation: 2) == nil && p.promoteToExecuting(oldw, at: at(96)) == nil)
check("cancel last waiter never invents grace or execution", p.release(neww, at: at(96)) == .released(graceUntil: nil) && p.graceDeadline(poolID: "main", tabID: 0, generation: 2) == nil)

let view = p.rotateView(poolID: "main", tabID: 0, at: at(96))!
guard case .granted(let oldViewToken) = p.acquire(poolID: "main", tabID: 0, generation: view.generation, role: .waiting, at: at(97)) else { fatalError("view waiter") }
let view2 = p.rotateView(poolID: "main", tabID: 0, at: at(97))!
check("rotated view has fresh generation and remembers waiter", view2.generation == view.generation + 1 && p.isAgentInUse(poolID: "main", tabID: 0, generation: view2.generation, at: at(98)))
let executed = p.promoteToExecuting(oldViewToken, at: at(98))!
check("old generation token is only a remapped alias not a new action", executed.tab == view2 && p.release(oldViewToken, at: at(99)) == .released(graceUntil: at(114)) && p.release(oldViewToken, at: at(100)) == .noop)

let cap = BrowserLeasePolicy(capacity: 2)
cap.registerTab(poolID: "own", tabID: 0, generation: 1, at: base)
cap.registerTab(poolID: "other", tabID: 0, generation: 1, at: base)
guard case .granted(let ow) = cap.acquire(poolID: "other", tabID: 0, generation: 1, role: .executing, at: base),
      case .granted(let vis) = cap.acquire(poolID: "other", tabID: 0, generation: 1, role: .visible, at: base),
      case .granted(let take) = cap.acquire(poolID: "own", tabID: 0, generation: 1, role: .userTakeover, at: base) else { fatalError("roles") }
check("full registry has no evictable victim when siblings execute or are visible", cap.evictionVictim(for: "own", at: at(1)) == nil)
check("takeover blocks newer agent write and expiry", cap.acquire(poolID: "own", tabID: 0, generation: 1, role: .waiting, at: at(1)) == .busy(retryAfter: 1) && cap.expireIfDue(poolID: "own", tabID: 0, generation: 1, at: at(1000), reason: .memoryPressure) == .protected)
_ = cap.release(ow, at: at(1))
check("executing completion keeps pending grace internal while visibility remains; tab stays protected",
      cap.graceDeadline(poolID: "other", tabID: 0, generation: 1) == nil && cap.evictionVictim(for: "own", at: at(10)) == nil)
_ = cap.release(vis, at: at(20)); _ = cap.release(take, at: at(20))
check("idle sibling selected only after all roles and grace expire", cap.evictionVictim(for: "own", at: at(21))?.tab.poolID == "other")
cap.setIdleTimeout(300); cap.pauseMaintenance()
check("background stops maintenance and long TTL re-anchors to idle start", cap.nextMaintenanceDeadline(at: at(50)) == nil && cap.resumeMaintenance(at: at(50)).isEmpty)
check("exact 300s boundary expires on foreground", cap.expireIfDue(poolID: "own", tabID: 0, generation: 1, at: at(500), reason: .idleTTL).isExpired)

let ephemeral = SessionHandle(domain: .ephemeral, id: "private-e2e", generation: 7)
check("private handle binds at construction", BrowserPrivacyPolicy.mode(for: ephemeral).isEphemeral && !BrowserPrivacyPolicy.allows(BrowserPrivacyPolicy.mode(for: ephemeral), revoked: false, expired: false, generationCurrent: true, nativeIsolation: .ordinaryDefault))
check("no URL/cookie/log/screenshot download sink in private", !BrowserPrivacyPolicy.allows(.getCookies, mode: .ephemeral(ephemeral)) && !BrowserPrivacyPolicy.allows(.screenshot, mode: .ephemeral(ephemeral)) && !BrowserPrivacyPolicy.allows(.fetch, mode: .ephemeral(ephemeral)) && !BrowserPrivacyPolicy.allows(.download, mode: .ephemeral(ephemeral)) && !BrowserPrivacyPolicy.allows(.history, mode: .ephemeral(ephemeral)) && !BrowserPrivacyPolicy.allows(.cookieBackup, mode: .ephemeral(ephemeral)))
check("private allows isolated navigation/cookies/js/window/open/rebuild", [.navigate, .read, .executeJS, .setCookies, .windowOpen, .rebuild].allSatisfy { BrowserPrivacyPolicy.allows($0, mode: .ephemeral(ephemeral)) })
let ordinary = BrowserPrivacyPolicy.mode(for: SessionHandle(id: "normal"))
check("ordinary keeps default feature set and user restore", BrowserPrivacyPolicy.allows(.getCookies, mode: ordinary) && BrowserPrivacyPolicy.canPersistOrRestoreURL(ordinary) && BrowserPrivacyPolicy.canCreateScreenshotFile(ordinary))
check("log helpers contain byte count not URL", BrowserLogSanitizer.urlBytes("https://x.invalid/secret?sentinel=1") == 35 && !BrowserLogSanitizer.error(NSError(domain: "E", code: 7, userInfo: [NSLocalizedDescriptionKey: "sentinel"])).contains("sentinel"))

var press = VoicePressGesture(policy: .init())
let centre = VoicePoint(x: 17, y: 17), tap = VoicePoint(x: 22, y: 17)
_ = press.began(fromButton: true, location: tap, origin: centre, at: 5)
check("real button-originated short press activates", press.ended(at: tap, time: 5.2) == .activate)
var wrong = VoicePressGesture()
_ = wrong.began(fromButton: false, location: tap, origin: centre, at: 5)
check("outside-origin press rejected", wrong.ended(at: tap, time: 5.21) == .rejected(.wrongOwner))
var hold = VoicePressGesture()
_ = hold.began(fromButton: true, location: tap, origin: centre, at: 5)
check("long press is cancelled not truncated", !hold.changed(to: tap, at: 5.81) && hold.ended(at: tap, time: 5.9) == .rejected(.longPress))
var left = VoicePressGesture()
_ = left.began(fromButton: true, location: tap, origin: centre, at: 5)
_ = left.changed(to: VoicePoint(x: 80, y: 80), at: 5.1)
check("returning to mic cannot activate", left.ended(at: tap, time: 5.2) != .activate)
var interrupted = VoicePressGesture()
_ = interrupted.began(fromButton: true, location: tap, origin: centre, at: 5)
interrupted.systemCancelled(.leftForeground)
check("system interrupt leaves no residue", !interrupted.isPressing && interrupted.ended(at: tap, time: 5.25) != .activate)
var refreshed = VoicePressGesture()
_ = refreshed.began(fromButton: true, location: tap, origin: centre, at: 5)
check("fresh movement cannot renew a physical press", refreshed.changed(to: tap, at: 5.79) && refreshed.ended(at: tap, time: 5.81) == .rejected(.longPress))
_ = refreshed.began(fromButton: true, location: tap, origin: centre, at: 6)
refreshed.resetContact()
check("gesture reset suppresses stray release and permits next touch", refreshed.ended(at: tap, time: 6.1) != .activate && refreshed.began(fromButton: true, location: tap, origin: centre, at: 7) != nil && refreshed.ended(at: tap, time: 7.1) == .activate)
check("44pt target is symmetrically larger and separate from text", VoicePressGesture().policy.hitRadius == 22 && VoicePressPolicy().requiredComposerSpace >= 50)

func source(_ relative: String) -> String {
    let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("src/ios/" + relative)
    return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}
let micSource = source("Views/Chat/AIChatView/Composer/MicButton.swift")
check("mic adapter injects a single elapsed clock and observes cancelled gestures",
      micSource.contains("at: now()") && micSource.contains("time: now()") && !micSource.contains("value.time")
      && micSource.contains(".updating($gestureActive)") && micSource.contains("press.resetContact()"))
let speechSource = source("Agent/Speech/SpeechRecognitionManager.swift")
check("speech rollback releases tap/request/session and rejects late recognition callbacks",
      speechSource.contains("defer { if !didStart { tearDown() } }")
      && speechSource.contains("self.recognitionRequest === request")
      && speechSource.contains("inputNode.removeTap(onBus: 0)") && speechSource.contains("request?.endAudio()")
      && speechSource.contains("setActive(false, options: .notifyOthersOnDeactivation)"))
let poolSource = source("Agent/BrowserUse/BrowserTabPool.swift")
check("pool shares its registry's clock with scheduled wakeups",
      poolSource.contains("registry.clock.now()") && poolSource.contains("try await clock.sleep(clock.delayNanoseconds")
      && !poolSource.contains("Date()") && !poolSource.contains("timeIntervalSinceNow")
      && poolSource.contains("if policy.totalTabs == 0 { _ = policy.setIdleTimeout(Self.storedIdleTimeout()) }"))
let privacyModeSource = source("R20Interaction/BrowserPrivacyPolicy.swift")
let managerSource = source("Agent/BrowserUse/BrowserUseManager.swift")
check("R20 UI browser lease denies drafts, stale handles and unleased private roots",
      privacyModeSource.contains("static func trusted(") && privacyModeSource.contains("guard let handle = mode.handle, leaseCurrent")
      && privacyModeSource.contains("return ordinarySessionLoaded && !exactEphemeralRoot")
      && source("Agent/Chat/AIChatViewModel.swift").contains("browserTabPool = BrowserTabPool(privacy: .denied)"))
check("private WebKit domain rejects shared minis, history, print and download sinks",
      managerSource.contains("if browserPrivacy.isOrdinary {\n            config.setURLSchemeHandler")
      && managerSource.contains("BrowserHistoryStore.shared.record")
      && managerSource.contains("guard browserCanRun, browserPrivacyMode.isOrdinary")
      && managerSource.contains("decisionHandler(access.download ? .download : .cancel, preferences)"))

var ledger = VoiceTranscriptionLedger()
let oldTask = ledger.register(); ledger.invalidate(); let newTask = ledger.register()
check("old transcription cannot finish or decrement newer task", !ledger.finish(oldTask) && !ledger.acceptsResult(oldTask) && ledger.inFlight.count == 1)
check("new task finishes once", ledger.finish(newTask) && !ledger.finish(newTask) && ledger.inFlight.isEmpty)
var intent = VoiceStartIntent(); let pending = intent.begin()!
check("duplicate tap while launching ignored", intent.begin() == nil)
intent.cancel(); let fresh = intent.begin()!
check("late permission result rejected after cancel or newer tap", !intent.consume(pending) && intent.consume(fresh) && !intent.consume(fresh))
check("background cancels pending launch, live capture has explicit stop policy", VoiceBackgroundPolicy.action(hasPendingStart: true, isRecording: false) == .cancelPendingStart && VoiceBackgroundPolicy.action(hasPendingStart: false, isRecording: true) == .stopCapture)

print(failures == 0 ? "ALL PASSED" : "FAILURES \(failures)")
if failures != 0 { exit(1) }

private extension BrowserExpiryResult { var isExpired: Bool { if case .expired = self { return true }; return false } }
