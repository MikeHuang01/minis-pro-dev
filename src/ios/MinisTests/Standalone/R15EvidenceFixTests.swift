#!/usr/bin/env swift
// R15 evidence fixes: R13_EVIDENCE on device found
//  1. Info.plist had no NSBonjourServices array -> `minis-bonjour types/list`
//     returned an empty list with restricted=true;
//  2. `minis-debug logs` returned "MinisDebugLogReader bridge unavailable"
//     because NSClassFromString(@"MinisDebugLogReader") never matches the
//     Swift runtime name "Minis.MinisDebugLogReader".
// This script checks the real Info.plist and the source contracts that fix both.
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let root = ios.deletingLastPathComponent().deletingLastPathComponent()
func readIOS(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func readRoot(_ rel: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}

let plistURL = ios.appendingPathComponent("Info.plist")
let plistData = (try? Data(contentsOf: plistURL)) ?? Data()
let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any]
check("Info.plist parses", plist != nil)

let expected: Set<String> = [
    "_ictrl._tcp", "_remotepairing-pairable-host._tcp", "_remotepairing._tcp", "_remoted._tcp",
    "_hap._tcp", "_matter._tcp", "_matterc._udp", "_hue._tcp",
    "_airplay._tcp", "_googlecast._tcp", "_raop._tcp", "_spotify-connect._tcp", "_daap._tcp",
    "_dpap._tcp", "_companion-link._tcp",
    "_ipp._tcp", "_ipps._tcp", "_printer._tcp", "_uscan._tcp", "_scanner._tcp",
    "_smb._tcp", "_afpovertcp._tcp", "_nfs._tcp", "_webdav._tcp",
    "_http._tcp", "_https._tcp", "_ssh._tcp", "_sftp-ssh._tcp", "_workstation._tcp",
]
let plistTypes = (plist?["NSBonjourServices"] as? [String]) ?? []
check("Info.plist declares NSBonjourServices", !plistTypes.isEmpty)
check("all 29 upstream Bonjour types are declared", Set(plistTypes) == expected && plistTypes.count == 29)
check("no duplicate Bonjour types", Set(plistTypes).count == plistTypes.count)
check("every Bonjour type is _tcp or _udp", plistTypes.allSatisfy { $0.hasSuffix("._tcp") || $0.hasSuffix("._udp") })
let localNet = (plist?["NSLocalNetworkUsageDescription"] as? String) ?? ""
check("NSLocalNetworkUsageDescription is present", !localNet.isEmpty)

// PeerBridgeRules.typeCatalog must describe exactly the declared types; a
// declared-but-uncatalogued type would be listed as "other" by `types`.
let peer = readIOS("NativeOffloads/PeerBridge.swift")
// Service types are _name._tcp / _name._udp — the part after the dot keeps
// its leading underscore (`_ictrl._tcp`), so include `_` in the second class.
let pattern = "\\(\"(_[a-z0-9-]+\\.[_a-z]+)\""
var catalog = Set<String>()
if let regex = try? NSRegularExpression(pattern: pattern) {
    let ns = peer as NSString
    for m in regex.matches(in: peer, range: NSRange(location: 0, length: ns.length)) {
        catalog.insert(ns.substring(with: m.range(at: 1)))
    }
}
check("PeerBridgeRules.typeCatalog parses", catalog.count == 29)
check("typeCatalog equals the Info.plist declarations", catalog == expected && catalog == Set(plistTypes))
check("types --category list still derives from declared types", peer.contains("let row = typeCatalog.first { $0.type == t }") && peer.contains("let cat = row?.category ?? \"other\""))
check("Info.plist is the app target INFOPLIST_FILE", readIOS("Minis.xcodeproj/project.pbxproj").contains("INFOPLIST_FILE = \"$(SRCROOT)/Info.plist\""))

// Objective-C runtime names for the in-process minis-debug bridges.
let reader = readIOS("Debug/MinisDebugLogReader.swift")
let local = readIOS("Debug/DebugLocalDispatch.swift")
let offload = readIOS("NativeOffloads/DebugOffload.m")
check("MinisDebugLogReader pins @objc(MinisDebugLogReader)", reader.contains("@objc(MinisDebugLogReader) public final class MinisDebugLogReader: NSObject"))
check("MinisDebugLogReader still exposes sharedInstance", reader.contains("@objc(sharedInstance)"))
check("DebugLocalDispatch pins @objc(DebugLocalDispatch)", local.contains("@objc(DebugLocalDispatch) public final class DebugLocalDispatch: NSObject"))
check("DebugOffload looks up the short runtime name", offload.contains("NSClassFromString(@\"MinisDebugLogReader\")"))
check("DebugOffload has module-qualified name fallbacks", offload.contains("Minis.MinisDebugLogReader") && offload.contains("MinisApp.MinisDebugLogReader"))
check("DebugLocalDispatch lookup has module-qualified fallbacks", offload.contains("NSClassFromString(@\"Minis.DebugLocalDispatch\")") && offload.contains("NSClassFromString(@\"MinisApp.DebugLocalDispatch\")"))
check("cmd_logs error text still present for real failures", offload.contains("MinisDebugLogReader bridge unavailable"))
check("MinisDebugLogReader is in the sources phase", readIOS("Minis.xcodeproj/project.pbxproj").contains("MinisDebugLogReader.swift in Sources"))

// CI wiring.  R17 split the monolithic R16 build/publish workflow into an
// artifacts-only builder, a separate approval-gated releaser and an explicit
// regression-gate script.  These assertions follow that split without dropping
// the underlying coverage.
let workflow = readRoot(".github/workflows/r17-build.yml")
let runner = readRoot("scripts/r17_run_standalone_tests.sh")
let releaseWorkflow = readRoot(".github/workflows/release.yml")
let historicalR16 = readRoot("docs/history/R16-build-r4.yml.txt")
check("CI runs R15EvidenceFixTests", workflow.contains("scripts/r17_run_standalone_tests.sh") && runner.contains("R15EvidenceFixTests"))
check("CI static verification prints NSBonjourServices", workflow.contains("Print :NSBonjourServices"))
check("CI static verification fails if NSBonjourServices is missing", workflow.contains("bonjour_count") || workflow.contains("/tmp/bonjour.txt"))
check("candidate build workflow cannot publish a release", workflow.contains("contents: read") && !workflow.contains("gh release create"))
check("release is a separate approval-gated workflow", releaseWorkflow.contains("environment: release") && releaseWorkflow.contains("scripts/r17_verify_release.py"))
check("historical R16 release notes are preserved outside active workflows", historicalR16.contains("Fifteenth-round release") && historicalR16.contains("NSBonjourServices") && historicalR16.contains("MinisDebugLogReader"))

if failures > 0 {
    print("R15EvidenceFixTests FAILED (\(failures))")
    exit(1)
}
print("R15EvidenceFixTests passed")
