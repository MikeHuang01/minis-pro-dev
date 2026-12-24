#!/usr/bin/env swift
// R19.3: compiles the shipping Foundation-only EnvVarImport block from
// Shared/EnvVarStore.swift and executes parser / validation checks.
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
var failures = 0
var checks = 0
func check(_ label: String, _ ok: Bool) {
    checks += 1
    if ok { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}

let source = (try? String(contentsOf: iosRoot.appendingPathComponent("Shared/EnvVarStore.swift"), encoding: .utf8)) ?? ""
guard let begin = source.range(of: "// BEGIN EnvVarImport"),
      let end = source.range(of: "// END EnvVarImport", range: begin.upperBound..<source.endIndex) else {
    print("FAIL could not extract EnvVarImport from Shared/EnvVarStore.swift")
    exit(1)
}
let pureBlock = String(source[begin.lowerBound..<end.upperBound])

let childSource = ##"""
var checks = 0
var failures = 0
func verify(_ label: String, _ ok: Bool) {
    checks += 1
    if !ok { failures += 1; print("FAIL \(label)") }
}
func parsed(_ text: String, existing: Set<String> = []) -> [EnvVarImportCandidate] {
    (try? EnvVarImportParser.parse(text, existingKeys: existing)) ?? []
}
func candidate(_ rows: [EnvVarImportCandidate], _ key: String) -> EnvVarImportCandidate? {
    rows.first { $0.key == key }
}

// 1. Dotenv: export, spaces around =, comments, quotes, escapes, inline comment.
let env = """
# a comment
api_key = sk-cec...1fe2
export OPENAI_TOKEN = "abc def"
SINGLE='literal # hash $x'
INLINE=value   # trailing comment
HASHED=abc#def
HASH_SPACE=abc #comment
ESCAPED="a\\"b\\\\c"
TAB="a\\tb"
EQUAL=p@ss=word
"""
let rows = parsed(env, existing: ["API_KEY"])
verify("api_key is upper-cased and marked existing", candidate(rows, "API_KEY")?.value == "sk-cec...1fe2" && candidate(rows, "API_KEY")?.existing == true)
verify("export prefix and quoted value", candidate(rows, "OPENAI_TOKEN")?.value == "abc def")
verify("single quotes keep # and $ literally", candidate(rows, "SINGLE")?.value == "literal # hash $x")
verify("inline comment after whitespace is stripped", candidate(rows, "INLINE")?.value == "value")
verify("hash inside unquoted value is preserved", candidate(rows, "HASHED")?.value == "abc#def" && candidate(rows, "HASH_SPACE")?.value == "abc")
verify("double-quote backslash escapes decode", candidate(rows, "ESCAPED")?.value == "a\"b\\c" && candidate(rows, "TAB")?.value == "a\tb")
verify("unquoted value keeps equals signs", candidate(rows, "EQUAL")?.value == "p@ss=word")
verify("all nine valid dotenv keys present", rows.filter(\.isValid).count == 9)

// 2. Invalid rows stay visible and are neither renamed nor written.
let bad = """
1BAD=x
BAD-NAME=x
NO_EQUALS_HERE
EMPTY=
BROKEN="unterminated
NEWLINE="a\\nb"
GOOD=ok
"""
let badRows = parsed(bad)
verify("invalid keys report invalidName", candidate(badRows, "1BAD")?.issue == .invalidName && candidate(badRows, "BAD-NAME")?.issue == .invalidName && candidate(badRows, "NO_EQUALS_HERE")?.issue == .invalidName)
verify("empty or malformed values report invalidValue", candidate(badRows, "EMPTY")?.issue == .invalidValue && candidate(badRows, "BROKEN")?.issue == .invalidValue && candidate(badRows, "NEWLINE")?.issue == .invalidValue)
verify("valid row beside invalid rows is kept", candidate(badRows, "GOOD")?.value == "ok" && candidate(badRows, "GOOD")?.isValid == true)
verify("invalid rows are counted for skipped summary", badRows.filter { !$0.isValid }.count == 6)

// 3. Duplicate names: last valid assignment wins, once.
let dup = parsed("DUP=one\nDUP=two\ndup=three", existing: ["DUP"])
verify("duplicate key collapses to one row", dup.count == 1 && dup.first?.key == "DUP")
verify("last value wins and existing is case-insensitive", dup.first?.value == "three" && dup.first?.existing == true)

// 4. JSON object (scalar, number, bool, nested value/note) and wrapped/array shapes.
let jsonObject = parsed(#"{"FOO":"bar","N":"123","NUM":12,"YES":true,"NESTED":{"value":"v","note":"my note"}}"#)
verify("JSON object scalar string/number/bool", candidate(jsonObject, "FOO")?.value == "bar" && candidate(jsonObject, "NUM")?.value == "12" && candidate(jsonObject, "YES")?.value == "true")
verify("JSON nested object carries value and note", candidate(jsonObject, "NESTED")?.value == "v" && candidate(jsonObject, "NESTED")?.note == "my note")
let wrapped = parsed(#"{"variables":[{"key":"A","value":"1"},{"key":"bad name","value":"x"},{"key":"B","value":42,"note":"n"}]}"#)
verify("wrapped variables array", candidate(wrapped, "A")?.value == "1" && candidate(wrapped, "B")?.value == "42" && candidate(wrapped, "B")?.note == "n")
verify("invalid JSON row becomes invalidName", wrapped.first { $0.key == "bad name" }?.issue == .invalidName)
let array = parsed(#"[{"key":"X","value":"y"}]"#)
verify("top-level array of rows", array.count == 1 && array.first?.key == "X" && array.first?.value == "y")

// 5. Errors and Bot's 500-variable limit.
func throwsError(_ text: String, _ expected: EnvVarImportParseError) -> Bool {
    do { _ = try EnvVarImportParser.parse(text); return false }
    catch let e as EnvVarImportParseError { return e == expected }
    catch { return false }
}
verify("empty text is rejected as emptyText", throwsError("   \n\t ", .emptyText))
verify("comments only is noVariables", throwsError("# only\n\n# comments", .noVariables))
verify("malformed JSON is noVariables", throwsError("{not-json", .noVariables))
let many = (0..<501).map { "KEY_\($0)=v\($0)" }.joined(separator: "\n")
verify("501 dotenv variables exceed the limit", throwsError(many, .tooMany))
let exactly500 = (0..<500).map { "KEY_\($0)=v\($0)" }.joined(separator: "\n")
verify("500 dotenv variables are accepted", parsed(exactly500).count == 500)
let jsonMany = "{" + (0..<501).map { "\"KEY_\($0)\":\"v\"" }.joined(separator: ",") + "}"
verify("501 JSON variables exceed the limit", throwsError(jsonMany, .tooMany))

if failures > 0 { exit(1) }
print("PASS \(checks) env-import parser checks")
"""##

let temporary = FileManager.default.temporaryDirectory
    .appendingPathComponent("r193-env-import-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temporary) }
let mainURL = temporary.appendingPathComponent("main.swift")
do {
    try ("import Foundation\n" + pureBlock + "\n" + childSource).write(to: mainURL, atomically: true, encoding: .utf8)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["swift", mainURL.path]
    try process.run()
    process.waitUntilExit()
    check("shipping EnvVarImport parser compiles and passes all executable checks", process.terminationStatus == 0)
} catch {
    check("run env-import harness: \(error)", false)
}

print("\n\(failures == 0 ? "R193EnvImportTests passed" : "R193EnvImportTests FAILED (\(failures))")")
exit(failures == 0 ? 0 : 1)
