#!/usr/bin/env swift
// R19.4: compiles the shipping Foundation-only EnvVarImport + EnvVarExport
// blocks from Shared/EnvVarStore.swift and executes format / round-trip checks.
// The expected file texts are Minis Bot's shared v1 vectors
// (src/shared/envvars/export-cases.json from OpenMinis/OpenMinis).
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
func block(_ name: String) -> String? {
    guard let begin = source.range(of: "// BEGIN \(name)"),
          let end = source.range(of: "// END \(name)", range: begin.upperBound..<source.endIndex) else { return nil }
    return String(source[begin.lowerBound..<end.upperBound])
}
guard let importBlock = block("EnvVarImport"), let exportBlock = block("EnvVarExport") else {
    print("FAIL could not extract EnvVarImport/EnvVarExport from Shared/EnvVarStore.swift")
    exit(1)
}

let viewSource = (try? String(contentsOf: iosRoot.appendingPathComponent("Views/Settings/EnvironmentVariablesView.swift"), encoding: .utf8)) ?? ""
check("toolbar exposes the Export Variables entry", viewSource.contains("AppLocalized(\"Export Variables\")") && viewSource.contains("square.and.arrow.up"))
check("export sheet is presented with every store entry", viewSource.contains("EnvVarExportSheet(entries: exportEntries)") && viewSource.contains("store.entries.map"))
check("export uses the system file exporter and expiring clipboard", viewSource.contains(".fileExporter(") && viewSource.contains("UIPasteboard.general") && viewSource.contains("EnvVarExport.clipboardClearSeconds"))
check("export never stages a file in the app container", !viewSource.contains("temporaryDirectory") && !viewSource.contains("documentDirectory"))

let childSource = ##"""
var checks = 0
var failures = 0
func verify(_ label: String, _ ok: Bool) {
    checks += 1
    if !ok { failures += 1; print("FAIL \(label)") }
}
func entry(_ key: String, _ value: String, _ note: String = "") -> EnvVarExportEntry {
    EnvVarExportEntry(key: key, value: value, note: note)
}
func parsed(_ text: String, existing: Set<String> = []) -> [EnvVarImportCandidate] {
    (try? EnvVarImportParser.parse(text, existingKeys: existing)) ?? []
}
func candidate(_ rows: [EnvVarImportCandidate], _ key: String) -> EnvVarImportCandidate? {
    rows.first { $0.key == key }
}

// 1. Minis Bot shared v1 export vectors (src/shared/envvars/export-cases.json).
verify("base64 is the default mode", EnvVarExportMode.defaultMode == .base64 && EnvVarExportMode.allCases.count == 3)
verify("only template carries no secrets", !EnvVarExportMode.template.carriesSecrets && EnvVarExportMode.base64.carriesSecrets && EnvVarExportMode.plain.carriesSecrets)
verify("header values are base64 / plain / none",
       EnvVarExport.header(.base64) == "# minis-env-export v1 values=base64"
       && EnvVarExport.header(.plain) == "# minis-env-export v1 values=plain"
       && EnvVarExport.header(.template) == "# minis-env-export v1 values=none")

let templateVector = EnvVarExport.serialize([entry("OPENAI_API_KEY", "sk-abcdef", "OpenAI"), entry("GITHUB_TOKEN", "ghp_xxx")], mode: .template)
verify("vector: template carries no values",
       templateVector == "# minis-env-export v1 values=none\n# OpenAI\nOPENAI_API_KEY=\nGITHUB_TOKEN=\n")

let base64Vector = EnvVarExport.serialize([entry("OPENAI_API_KEY", "sk-abcdef"), entry("PORT", "8080")])
verify("vector: base64 is the default and encodes everything",
       base64Vector == "# minis-env-export v1 values=base64\nOPENAI_API_KEY=base64:c2stYWJjZGVm\nPORT=base64:ODA4MA==\n")

let plainSafeVector = EnvVarExport.serialize([entry("PORT", "8080"), entry("BASE_URL", "https://api.example.com/v1")], mode: .plain)
verify("vector: plain writes bare safe values",
       plainSafeVector == "# minis-env-export v1 values=plain\nPORT=8080\nBASE_URL=https://api.example.com/v1\n")

let plainSpacesVector = EnvVarExport.serialize([entry("GREETING", "hello world"), entry("PORT", "8080")], mode: .plain)
verify("vector: plain falls back to base64 for spaces",
       plainSpacesVector == "# minis-env-export v1 values=plain\nGREETING=base64:aGVsbG8gd29ybGQ=\nPORT=8080\n")

let plainPaddingVector = EnvVarExport.serialize([entry("PADDED", " x")], mode: .plain)
verify("vector: plain falls back for leading whitespace",
       plainPaddingVector == "# minis-env-export v1 values=plain\nPADDED=base64:IHg=\n")

let pem = "-----BEGIN KEY-----\nabc\n-----END KEY-----"
let plainPemVector = EnvVarExport.serialize([entry("PRIVATE_KEY", pem)], mode: .plain)
verify("vector: plain falls back for newlines (PEM)",
       plainPemVector == "# minis-env-export v1 values=plain\nPRIVATE_KEY=base64:LS0tLS1CRUdJTiBLRVktLS0tLQphYmMKLS0tLS1FTkQgS0VZLS0tLS0=\n")

let plainPrefixVector = EnvVarExport.serialize([entry("LITERAL", "base64:not-really")], mode: .plain)
verify("vector: plain falls back when the value starts with base64:",
       plainPrefixVector == "# minis-env-export v1 values=plain\nLITERAL=base64:YmFzZTY0Om5vdC1yZWFsbHk=\n")

let plainTrickyVector = EnvVarExport.serialize([entry("TRICKY", "a#b\"c"), entry("SPACED", "a b")], mode: .plain)
verify("vector: plain falls back for hash and quotes",
       plainTrickyVector == "# minis-env-export v1 values=plain\nTRICKY=base64:YSNiImM=\nSPACED=base64:YSBi\n")

let plainNonASCIIVector = EnvVarExport.serialize([entry("NAME", "café")], mode: .plain)
verify("vector: plain keeps non-ascii out of bare form",
       plainNonASCIIVector == "# minis-env-export v1 values=plain\nNAME=base64:Y2Fmw6k=\n")

let plainEmptyVector = EnvVarExport.serialize([entry("EMPTY", "")], mode: .plain)
verify("vector: empty value stays empty in plain",
       plainEmptyVector == "# minis-env-export v1 values=plain\nEMPTY=\n")
verify("empty value is bare in every mode",
       EnvVarExportMode.allCases.allSatisfy { EnvVarExport.serialize([entry("EMPTY", "")], mode: $0) == EnvVarExport.header($0) + "\nEMPTY=\n" })

let noteVector = EnvVarExport.serialize([entry("A", "1", "line1\nline2")], mode: .base64)
verify("vector: notes are emitted above the key and escaped to one line",
       noteVector == "# minis-env-export v1 values=base64\n# line1 line2\nA=base64:MQ==\n")
verify("oneLine matches Bot's CRLF collapse",
       EnvVarExport.oneLine("one\r\n  two\n") == "one two"
       && EnvVarExport.serialize([entry("A", "1", "one\r\n  two\n")], mode: .base64) == "# minis-env-export v1 values=base64\n# one two\nA=base64:MQ==\n")

let upperVector = EnvVarExport.serialize([entry("ALREADY_UPPER", "v")], mode: .base64)
verify("vector: keys are written as stored (already uppercase)",
       upperVector == "# minis-env-export v1 values=base64\nALREADY_UPPER=base64:dg==\n")

// 2. Bare-safe rule and list order.
for value in ["8080", "user@host:/p_a-t.h+x=y,z", "https://api.example.com/v1"] {
    verify("bare-safe accepts \(value)", EnvVarExport.isBareSafe(value))
}
for value in ["", "a b", " x", "x ", "base64:x", "a#b", "café", "a\nb", "a\tb", "https://a.b/c?"] {
    verify("bare-safe rejects \(value.debugDescription)", !EnvVarExport.isBareSafe(value))
}
let orderVector = EnvVarExport.serialize([entry("ZED", "1"), entry("ALPHA", "2")])
verify("store list order is preserved, not sorted",
       orderVector == "# minis-env-export v1 values=base64\nZED=base64:MQ==\nALPHA=base64:Mg==\n")

// 3. Notes, disabled variables and the confirmation count.
let disabledEntries = [
    entry("DISABLED_VAR", "secret", "kept while switched off"),
    entry("ENABLED_VAR", "ok")
]
verify("disabled variables are exported like any other",
       EnvVarExport.serialize(disabledEntries)
       == "# minis-env-export v1 values=base64\n# kept while switched off\nDISABLED_VAR=base64:c2VjcmV0\nENABLED_VAR=base64:b2s=\n")
verify("usable secrets count every non-empty value, disabled included",
       EnvVarExport.usableSecretCount(disabledEntries) == 2
       && EnvVarExport.usableSecretCount([entry("A", ""), entry("B", "x"), entry("C", " ")]) == 2)
verify("template keeps notes but carries no values",
       EnvVarExport.serialize([entry("WITH_NOTE", "v", "my note"), entry("PLAIN_VAR", "x")], mode: .template)
       == "# minis-env-export v1 values=none\n# my note\nWITH_NOTE=\nPLAIN_VAR=\n")

// 4. Round trip through the shipping EnvVarImportParser.
let trickyEntries: [EnvVarExportEntry] = [
    entry("QUOTED", "a\"b'c\\d=e#f$g"),
    entry("SPACED", "hello world"),
    entry("TABBED", "a\tb"),
    entry("URL", "https://user@example.com:8443/path?a=b#frag"),
    entry("LITERAL_PREFIX", "base64:not-really"),
    entry("SPACE_ONLY", " "),
    entry("EMPTY", ""),
    entry("DISABLED_VAR", "still-exported", "disabled on this device"),
    entry("MINIS_SHORTCUT_OPT_NOTE", "line1\nline2 \"quoted\" \\ path $HOME # café 😀", "multi\nline note")
]
for exportMode in [EnvVarExportMode.base64, EnvVarExportMode.plain] {
    let text = EnvVarExport.serialize(trickyEntries, mode: exportMode)
    let back = parsed(text)
    verify("\(exportMode.rawValue): round trip keeps every non-empty value", trickyEntries.filter { !$0.value.isEmpty }.allSatisfy { item in
        guard let row = candidate(back, item.key) else { return false }
        return row.isValid && row.value == item.value
    })
    verify("\(exportMode.rawValue): literal base64: value survives exactly one decode",
           candidate(back, "LITERAL_PREFIX")?.value == "base64:not-really")
    verify("\(exportMode.rawValue): newline/Unicode shortcut value stays valid",
           candidate(back, "MINIS_SHORTCUT_OPT_NOTE")?.value == "line1\nline2 \"quoted\" \\ path $HOME # café 😀")
    verify("\(exportMode.rawValue): notes are comments, not variables, and are not restored by Pro import",
           text.contains("# disabled on this device\n") && text.contains("# multi line note\n")
           && back.count == trickyEntries.count && candidate(back, "DISABLED_VAR")?.note == nil)
    verify("\(exportMode.rawValue): empty value is bare and still rejected by Pro import",
           text.contains("\nEMPTY=\n") && candidate(back, "EMPTY")?.issue == .invalidValue)
}
let templateBack = parsed(EnvVarExport.serialize(trickyEntries, mode: .template))
verify("template: keys come back, all empty and not importable",
       templateBack.count == trickyEntries.count && templateBack.map(\.key) == trickyEntries.map(\.key)
       && templateBack.allSatisfy { $0.issue == .invalidValue && $0.value.isEmpty })
verify("template: values never appear in the text",
       !EnvVarExport.serialize(trickyEntries, mode: .template).contains("still-exported")
       && !EnvVarExport.serialize(trickyEntries, mode: .template).contains("café")
       && !EnvVarExport.serialize(trickyEntries, mode: .template).contains("line2"))

// 5. base64: import rules (spec section 2) and store-supported value boundaries.
verify("base64: padded value decodes", EnvVarImportParser.decodeEnvValue("base64:YQ==") == "a")
verify("base64: unpadded value decodes", EnvVarImportParser.decodeEnvValue("base64:YQ") == "a")
verify("base64: quoted value decodes", EnvVarImportParser.decodeEnvValue("\"base64:YQ==\"") == "a")
verify("base64: invalid payload never falls back to literal text",
       EnvVarImportParser.decodeEnvValue("base64:not-really") == nil
       && candidate(parsed("BAD=base64:not-really"), "BAD")?.issue == .invalidValue)
verify("base64: empty payload decodes to empty then is rejected as invalid",
       EnvVarImportParser.decodeEnvValue("base64:") == ""
       && candidate(parsed("EMPTY_B64=base64:"), "EMPTY_B64")?.issue == .invalidValue)
verify("base64: invalid UTF-8 is rejected", candidate(parsed("BAD_UTF8=base64:/w=="), "BAD_UTF8")?.issue == .invalidValue)
verify("base64: malformed padding is rejected",
       candidate(parsed("BAD_PAD=base64:YQ==="), "BAD_PAD")?.issue == .invalidValue
       && candidate(parsed("BAD_PAD2=base64:Y=Q="), "BAD_PAD2")?.issue == .invalidValue)
verify("base64: newlines still rejected for ordinary variables the store would strip",
       candidate(parsed("NEWLINE=base64:YQpi"), "NEWLINE")?.issue == .invalidValue)

// 6. Empty store: header + newline only; importer reports no variables.
for emptyMode in EnvVarExportMode.allCases {
    verify("empty store: \(emptyMode.rawValue) is header + newline only",
           EnvVarExport.serialize([], mode: emptyMode) == EnvVarExport.header(emptyMode) + "\n")
}
verify("empty store: importer reports no variables",
       parsed(EnvVarExport.serialize([], mode: .base64)).isEmpty && EnvVarExport.usableSecretCount([]) == 0)

if failures > 0 { exit(1) }
print("PASS \(checks) env-export checks")
"""##

let temporary = FileManager.default.temporaryDirectory
    .appendingPathComponent("r194-env-export-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temporary) }
let mainURL = temporary.appendingPathComponent("main.swift")
do {
    try ("import Foundation\n" + importBlock + "\n" + exportBlock + "\n" + childSource).write(to: mainURL, atomically: true, encoding: .utf8)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["swift", mainURL.path]
    try process.run()
    process.waitUntilExit()
    check("shipping EnvVarExport + EnvVarImport blocks compile and pass all executable checks", process.terminationStatus == 0)
} catch {
    check("run env-export harness: \(error)", false)
}

print("\n\(failures == 0 ? "R194EnvExportTests passed" : "R194EnvExportTests FAILED (\(failures))")")
exit(failures == 0 ? 0 : 1)
