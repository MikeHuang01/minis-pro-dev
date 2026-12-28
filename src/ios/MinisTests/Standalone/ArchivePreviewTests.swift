#!/usr/bin/env swift
// On macOS: swift src/ios/MinisTests/Standalone/ArchivePreviewTests.swift
// Exercise the production reader, not a parallel parser or the SwiftUI shell.
import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
let source = try String(contentsOf: root.appendingPathComponent("Views/ContentView/ArchivePreview.swift"), encoding: .utf8)
let parts = source.components(separatedBy: "// MARK: - Preview UI")
precondition(parts.count == 2 && parts[1].contains("ArchivePreviewReader.read(source)") && parts[1].contains("worker.cancel()"))
let harness = #"""
let folder = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("fixtures")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
let zipSample = Data(base64Encoded: "UEsDBBQAAAAIAC11nF0AAAAAAgAAAAAAAAAEAAAAZGlyLwMAUEsDBBQAAAgIAC11nF2GphA2BwAAAAUAAAAOAAAAZGlyL+ekuuS+iy50eHTLSM3JyQcAUEsDBBQAAAAIAC11nF1iMW3+DwAAAA0AAAAHAAAALi4vdGVzdMvLV0itKClKTC7JzM8DAFBLAQIUABQAAAAIAC11nF0AAAAAAgAAAAAAAAAEAAAAAAAAAAAAEAD9QQAAAABkaXIvUEsBAhQAFAAACAgALXWcXYamEDYHAAAABQAAAA4AAAAAAAAAAAAAAIABJAAAAGRpci/npLrkvosudHh0UEsBAhQAFAAAAAgALXWcXWIxbf4PAAAADQAAAAcAAAAAAAAAAAAAAIABVwAAAC4uL3Rlc3RQSwUGAAAAAAMAAwCjAAAAiwAAAAAA")!
let compressed = Data(base64Encoded: "H4sIAAAAAAACCu3UMQ6CMBQG4M6eoidoS6EwGRwdvUIjTSAhYKAmvYPX8BQOnsbEa1hcjEjiVIzh/5b3tjf8+V9RdZwEJrw0SZ7TG8+JPVVSEKrIDI691Z0/SZaJccY3O+22RhemC5f/RO6vzGX2nn8kZJQQ6pB/cDKmB23LdeH/wP18uV1PzDq7IrAMQ+55PmT+y/+vRv8/U7Hvv0D/gytNXbeowWIxxq3pbdAbX/sfffRfqBT9n0PTUuNsp/e2ahvUAQAAAAAAAAAAAAAAAOCvPQAeDFWlACgAAA==")!
func preview(_ ext: String, _ data: Data) throws -> ArchivePreviewReader.Listing {
    let file = folder.appendingPathComponent("sample." + ext)
    try data.write(to: file)
    return try ArchivePreviewReader.read(file)
}
func verify(_ name: String, _ ok: Bool) {
    guard ok else { print("FAIL " + name); exit(1) }
    print("PASS " + name)
}
for ext in ["zip", "JAR", "apk", "aar", "tar.gz", "tgz"] {
    let listing = try preview(ext, ext.hasSuffix("gz") ? compressed : zipSample)
    verify(ext + " dictionary and literal names", listing.items.map(\.path) == ["dir/", "dir/示例.txt", "../test"])
    verify(ext + " sizes and folder type", listing.items[0].directory && listing.items[1].size == 5 && listing.items[2].size == 13 && !listing.damaged && !listing.limited)
}
verify("no archive name used as a destination", !FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().appendingPathComponent("test").path))
verify("unrelated files keep their original preview", !ArchivePreviewReader.supports("only.gz") && !ArchivePreviewReader.supports("archive.zip.txt"))
var header = Data(repeating: 0, count: 512)
header[0] = 97
header[124] = 48
header[156] = 48
func checksum(_ input: Data) -> Data {
    var result = input
    result.replaceSubrange(148..<156, with: Array(repeating: UInt8(32), count: 8))
    let value = result.reduce(0) { $0 + Int($1) }
    let field = String(format: "%06o", value)
    result.replaceSubrange(148..<156, with: Array(field.utf8) + [0,32])
    return result
}
header = checksum(header)
let end = Data(repeating: 0, count: 1024)
let plain = try preview("tar", header + end)
verify("tar regular entry", plain.items.first?.path == "a" && plain.total == 1)
var bad = header
bad[0] = 98
verify("bad first checksum fails", (try? preview("tar", bad + end)) == nil)
let partial = try preview("tar", header + bad + end)
verify("later corruption is visible", partial.damaged && partial.items.count == 1)
var hostile = header
hostile.replaceSubrange(124..<136, with: [UInt8(0x80)] + Array(repeating: UInt8(255), count: 11))
verify("untrusted binary size rejected", (try? preview("tar", checksum(hostile) + end)) == nil)
var many = Data()
for _ in 0...ArchivePreviewReader.rowLimit { many.append(header) }
let capped = try preview("tar", many + end)
verify("capped listing with duplicate names", capped.limited && !capped.damaged && capped.items.count == ArchivePreviewReader.rowLimit && Set(capped.items.map(\.id)).count == capped.items.count)
var badDirectory = zipSample
badDirectory[badDirectory.count - 6] = 0xfe
verify("central directory offset checked", (try? preview("zip", badDirectory)) == nil)
verify("truncated ZIP", (try? preview("zip", Data(zipSample.dropLast()))) == nil)
verify("plain tar cannot masquerade as gzip", (try? preview("tgz", header + end)) == nil)
verify("invalid gzip", (try? preview("tgz", Data(compressed.prefix(8)))) == nil)
let empty = try preview("zip", Data([0x50,0x4b,5,6]) + Data(repeating: 0, count: 18))
verify("empty ZIP is valid", empty.items.isEmpty && !empty.damaged)
print("ArchivePreviewTests passed")
"""#
let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ArchivePreview-" + UUID().uuidString)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: directory) }
let main = directory.appendingPathComponent("main.swift")
try (parts[0] + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
process.arguments = ["swift", main.path, directory.path]
try process.run()
process.waitUntilExit()
if process.terminationStatus != 0 { throw NSError(domain: "ArchivePreviewTests", code: Int(process.terminationStatus)) }
