// R18 P1 executable policy harness. Compiled with the shipping
// SessionRefreshGate.swift by the standalone regression gate.
import Foundation

var r18GateFailures = 0
func gateCheck(_ label: String, _ ok: Bool) {
    if ok { print("  PASS \(label)") } else { print("  FAIL \(label)"); r18GateFailures += 1 }
}

func fp(_ revision: UInt64, count: Int, maxOrder: Int, partsLen: Int64, updatedMs: Int64 = 0, weighted: Int64? = nil, rowProduct: Int64 = 0) -> SessionMessageFingerprint {
    SessionMessageFingerprint(
        revision: revision,
        messageCount: count,
        maxSortOrder: maxOrder,
        sortOrderSum: maxOrder <= 0 ? 0 : Int64(count * (count + 1) / 2),
        updatedAtMilliSum: updatedMs,
        partsLengthSum: partsLen,
        partsLengthWeighted: weighted ?? partsLen,
        rowSortOrderProduct: rowProduct
    )
}

let base = fp(7, count: 3, maxOrder: 2, partsLen: 300, updatedMs: 1000, weighted: 900, rowProduct: 14)
gateCheck("unknown baseline must reload once", SessionRefreshGate.decide(known: nil, current: base, isRemoteSession: false) == .reload(.initial))
gateCheck("identical body-free aggregate skips decode", SessionRefreshGate.decide(known: base, current: base, isRemoteSession: false) == .skip(.noChange))
gateCheck("revision-only bump without content change is a no-op", SessionRefreshGate.decide(known: base, current: fp(8, count: 3, maxOrder: 2, partsLen: 300, updatedMs: 1000, weighted: 900, rowProduct: 14), isRemoteSession: false) == .skip(.revisionWithoutContentChange))
gateCheck("text length change with revision reloads", SessionRefreshGate.decide(known: base, current: fp(8, count: 3, maxOrder: 2, partsLen: 301, updatedMs: 1000, weighted: 900, rowProduct: 14), isRemoteSession: false) == .reload(.revisionChanged))
gateCheck("content drift without revision bump still reloads", SessionRefreshGate.decide(known: base, current: fp(7, count: 3, maxOrder: 2, partsLen: 301, updatedMs: 1000, weighted: 900, rowProduct: 14), isRemoteSession: false) == .reload(.contentDrift))
gateCheck("same length and count but weighted move reloads", SessionRefreshGate.decide(known: base, current: fp(7, count: 3, maxOrder: 2, partsLen: 300, updatedMs: 1000, weighted: 901, rowProduct: 14), isRemoteSession: false) == .reload(.contentDrift))
gateCheck("same count and order multiset but row reorder reloads", SessionRefreshGate.decide(known: base, current: fp(7, count: 3, maxOrder: 2, partsLen: 300, updatedMs: 1000, weighted: 900, rowProduct: 15), isRemoteSession: false) == .reload(.contentDrift))
gateCheck("remote sessions stay on conservative reload path", SessionRefreshGate.decide(known: base, current: base, isRemoteSession: true) == .reload(.remoteSession))
gateCheck("explicit force never silently skips", SessionRefreshGate.decide(known: base, current: base, isRemoteSession: false, force: true) == .reload(.forced))
var checkpoint = SessionRefreshGate.AwaitCheckpoint(sessionId: "s1", fingerprint: base, isProcessing: false, isCompacting: false, isTruncatingForRetry: false)
gateCheck("checkpoint accepts same session and fingerprint", SessionRefreshGate.isStillCurrent(checkpoint, sessionId: "s1", fingerprint: base))
gateCheck("checkpoint rejects switched session", !SessionRefreshGate.isStillCurrent(checkpoint, sessionId: "s2", fingerprint: base))
gateCheck("checkpoint rejects busy/compacting/truncating", {
    checkpoint = SessionRefreshGate.AwaitCheckpoint(sessionId: "s1", fingerprint: base, isProcessing: true, isCompacting: false, isTruncatingForRetry: false)
    return !SessionRefreshGate.isStillCurrent(checkpoint, sessionId: "s1", fingerprint: base)
}())
gateCheck("checkpoint rejects newer write fingerprint", !SessionRefreshGate.isStillCurrent(
    SessionRefreshGate.AwaitCheckpoint(sessionId: "s1", fingerprint: base, isProcessing: false, isCompacting: false, isTruncatingForRetry: false),
    sessionId: "s1", fingerprint: fp(8, count: 3, maxOrder: 2, partsLen: 300, updatedMs: 1000, weighted: 900, rowProduct: 14)))
gateCheck("interrupted unpersisted blocks protect visible content", SessionRefreshGate.hasUnpersistedInterruptedContent(canResume: true, candidateBlockCount: 4, committedBlockCount: 2) && !SessionRefreshGate.hasUnpersistedInterruptedContent(canResume: true, candidateBlockCount: 2, committedBlockCount: 2))

print(r18GateFailures == 0 ? "R18SessionRefreshGateTests passed" : "R18SessionRefreshGateTests FAILED (\(r18GateFailures))")
exit(r18GateFailures == 0 ? 0 : 1)
