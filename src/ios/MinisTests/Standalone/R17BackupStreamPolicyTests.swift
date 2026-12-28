// R17 D5 executable policy harness.
// Compiled together with the production Foundation-only
// Agent/Backup/BackupJSONLStreamReader.swift by r17_run_standalone_tests.sh.
// This is a real execution of the shipping reader, not a source-text grep.
import Foundation

struct R17EnvelopeValue: Codable, Equatable {
    let seq: Int
    let text: String
}

var r17Failures = 0
func r17Check(_ label: String, _ ok: Bool) {
    if ok { print("  PASS \(label)") } else { print("  FAIL \(label)"); r17Failures += 1 }
}

func r17Envelope(_ seq: Int, _ text: String, type: String = "MessageV2") -> String {
    let value: [String: Any] = ["seq": seq, "text": text]
    let object: [String: Any] = ["t": type, "v": 1, "d": value]
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return String(data: data, encoding: .utf8)!
}

let r17Root = FileManager.default.temporaryDirectory
    .appendingPathComponent("r17-jsonl-policy-\(UUID().uuidString)", isDirectory: true)
defer { try? FileManager.default.removeItem(at: r17Root) }
try FileManager.default.createDirectory(at: r17Root, withIntermediateDirectories: true)

// 1 / 10 / 100 shards, numeric ordering (plain string sorting would put the
// unsuffixed base file after the first numbered shard).
let manyDir = r17Root.appendingPathComponent("many", isDirectory: true)
try FileManager.default.createDirectory(at: manyDir, withIntermediateDirectories: true)
try (r17Envelope(0, "base") + "\n").write(to: manyDir.appendingPathComponent("messages.jsonl"), atomically: true, encoding: .utf8)
for n in 2...100 {
    let name = String(format: "messages-%04d.jsonl", n)
    try (r17Envelope(n - 1, "s\(n)") + "\n").write(to: manyDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
}
do {
    let diagnostics = BackupJSONLReaderDiagnostics()
    let reader = try BackupJSONLStreamReader<R17EnvelopeValue>(directory: manyDir, base: "messages", diagnostics: diagnostics)
    defer { reader.close() }
    var got: [Int] = []
    while let item = try reader.next() { got.append(item.seq) }
    r17Check("100 shards decode in numeric order", got == Array(0..<100))
    r17Check("shard count recorded", diagnostics.shardsRead == 100)
} catch {
    r17Failures += 1
    print("  FAIL 100-shard stream threw: \(error)")
}

// Chunk boundaries: force 2-byte reads so every multi-byte UTF-8 character
// straddles chunks. CRLF, blank lines and an unterminated last line also ride
// through the same shipping reader.
let splitDir = r17Root.appendingPathComponent("split", isDirectory: true)
try FileManager.default.createDirectory(at: splitDir, withIntermediateDirectories: true)
var splitText = "\r\n" + r17Envelope(1, "中文🙂é") + "\r\n   \n" + r17Envelope(2, "tail-без-newline")
try Data(splitText.utf8).write(to: splitDir.appendingPathComponent("items.jsonl"))
do {
    let diagnostics = BackupJSONLReaderDiagnostics()
    let limits = BackupJSONLStreamReader<R17EnvelopeValue>.Limits(maxLineBytes: 4096, chunkBytes: 2)
    let reader = try BackupJSONLStreamReader<R17EnvelopeValue>(directory: splitDir, base: "items", limits: limits, diagnostics: diagnostics)
    defer { reader.close() }
    let a = try reader.next()
    let b = try reader.next()
    let end = try reader.next()
    r17Check("UTF-8 split across chunks + CRLF + unterminated tail", a?.text == "中文🙂é" && b?.text == "tail-без-newline" && end == nil)
    r17Check("blank/whitespace lines are ignored", a?.seq == 1 && b?.seq == 2)
} catch {
    r17Failures += 1
    print("  FAIL split-boundary stream threw: \(error)")
}

// Bad lines and an oversized line: visible content-free positions, remaining
// records still decode, oversized tail reported once.
let badDir = r17Root.appendingPathComponent("bad", isDirectory: true)
try FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
let secret = "PRIVATE_BODY_MUST_NOT_APPEAR_IN_DIAGNOSTICS"
let good1 = r17Envelope(1, "ok1")
let badDecode = "{\"t\":\"MessageV2\",\"v\":1,\"d\":{\"seq\":\"wrong-type\",\"text\":\"\(secret)\"}}"
let good2 = r17Envelope(2, "ok2")
let huge = "{\"t\":\"MessageV2\",\"v\":1,\"d\":{\"seq\":99,\"text\":\"" + String(repeating: "x", count: 4096) + "\"}}"
let good3 = r17Envelope(3, "ok3")
let oversizedTail = "{\"t\":\"MessageV2\",\"v\":1,\"d\":{\"seq\":100,\"text\":\"" + String(repeating: "y", count: 4096)
try [good1, badDecode, good2, huge, good3, oversizedTail].joined(separator: "\n").write(to: badDir.appendingPathComponent("messages.jsonl"), atomically: true, encoding: .utf8)
do {
    let diagnostics = BackupJSONLReaderDiagnostics()
    let limits = BackupJSONLStreamReader<R17EnvelopeValue>.Limits(maxLineBytes: 512, chunkBytes: 64)
    let reader = try BackupJSONLStreamReader<R17EnvelopeValue>(directory: badDir, base: "messages", limits: limits, diagnostics: diagnostics)
    defer { reader.close() }
    var got: [Int] = []
    while let item = try reader.next() { got.append(item.seq) }
    r17Check("good records survive bad/oversized lines", got == [1, 2, 3])
    r17Check("exactly one bad decode + two oversized diagnostics", diagnostics.badLines == 3 && diagnostics.oversizedLines == 2)
    let positions = diagnostics.samples.map { "\($0.file):\($0.lineNumber):\($0.category)" }
    r17Check("positions are file:line:category", positions == ["messages.jsonl:2:decode", "messages.jsonl:4:oversized", "messages.jsonl:6:oversized"])
    let summary = diagnostics.summary
    r17Check("summary never contains line body/private text", !summary.contains(secret) && !summary.contains("xxxx") && !summary.contains("yyyy"))
} catch {
    r17Failures += 1
    print("  FAIL bad-line stream threw: \(error)")
}

// Missing streams differ by policy; a non-directory path is an I/O error.
let absent = r17Root.appendingPathComponent("absent", isDirectory: true)
do {
    let optional = try BackupJSONLStreamReader<R17EnvelopeValue>(directory: absent, base: "empty", required: false)
    optional.close()
    r17Check("missing optional stream is empty", try optional.next() == nil)
} catch { r17Failures += 1; print("  FAIL optional missing threw: \(error)") }
do {
    let required = try BackupJSONLStreamReader<R17EnvelopeValue>(directory: absent, base: "empty", required: true)
    required.close()
    r17Failures += 1
    print("  FAIL required missing stream did not throw")
} catch let error as BackupJSONLStreamError {
    r17Check("missing required stream throws", error == .missingRequiredFile(name: "empty.jsonl"))
}
catch { r17Failures += 1; print("  FAIL wrong missing-stream error: \(error)") }
let notDir = r17Root.appendingPathComponent("not-a-directory")
try Data("x".utf8).write(to: notDir)
do {
    let reader = try BackupJSONLStreamReader<R17EnvelopeValue>(directory: notDir, base: "messages", required: false)
    reader.close()
    r17Failures += 1
    print("  FAIL non-directory did not throw")
} catch { r17Check("non-directory data path throws", true) }

// Batch policy: records and bytes, both bounds. The batch array is the only
// accumulation; dropping it and requesting the next batch terminates at the
// real end of a 100-record shard.
let batchDir = r17Root.appendingPathComponent("batch", isDirectory: true)
try FileManager.default.createDirectory(at: batchDir, withIntermediateDirectories: true)
let batchLines = (0..<100).map { r17Envelope($0, String(repeating: "z", count: 64)) }.joined(separator: "\n") + "\n"
try batchLines.write(to: batchDir.appendingPathComponent("batch.jsonl"), atomically: true, encoding: .utf8)
do {
    let reader = try BackupJSONLStreamReader<R17EnvelopeValue>(directory: batchDir, base: "batch")
    defer { reader.close() }
    let policy = BackupJSONLBatchPolicy(maxRecords: 128, maxBytes: 600)
    let first = try reader.nextBatch(policy) ?? []
    r17Check("byte cap stops batch before record cap", first.count > 0 && first.count < 100)
    var seen = first.count
    while let batch = try reader.nextBatch(policy) { seen += batch.count }
    r17Check("subsequent batches reach exact stream end", seen == 100)
    r17Check("batch default is 128 records / 2 MiB", BackupJSONLBatchPolicy.default == BackupJSONLBatchPolicy(maxRecords: 128, maxBytes: 2 * 1024 * 1024))
} catch {
    r17Failures += 1
    print("  FAIL batch stream threw: \(error)")
}

// Rescue indexes use plain records, not envelopes. Ignore siblings, tolerate
// individual malformed lines and retain the last mapping for duplicate paths.
do {
    let index = splitDir.appendingPathComponent("files.index.jsonl")
    let values = [R17EnvelopeValue(seq: 1, text: "路径🙂"), R17EnvelopeValue(seq: 1, text: "末尾")]
    let lines = try values.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
    try Data(lines.joined(separator: "\r\n\ninvalid\n").utf8).write(to: index)
    try Data(lines[0].utf8).write(to: splitDir.appendingPathComponent("files.index-0002.jsonl"))
    var seen: [R17EnvelopeValue] = []
    try BackupJSONLStreamReader<R17EnvelopeValue>.forEachIndexRecord(at: index, chunkBytes: 2) { seen.append($0) }
    r17Check("plain file index retains order, skips bad rows and excludes siblings", seen == values)
} catch { r17Failures += 1; print("  FAIL plain index threw: \(error)") }

print(r17Failures == 0 ? "R17BackupStreamPolicyTests passed" : "R17BackupStreamPolicyTests FAILED (\(r17Failures))")
exit(r17Failures == 0 ? 0 : 1)
