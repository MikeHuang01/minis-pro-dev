#!/usr/bin/env swift
// [R19.6][T-vad-real-backend] VAD backend selection + energy fallback.
//
// The shipping Xcode build links RealTimeCutVADLibrary (Silero v5). This
// standalone test compiles the SHIPPING `Shared/Compat14/Compat14VAD.swift`
// with `-DIOS14_NO_VAD` (the Theos / no-SwiftPM configuration) against a tiny
// AppLogger shim and checks:
//   1. the factory logs and returns the energy fallback when the real library
//      is not linked;
//   2. EnergyVADBackend still implements the start/continue/end contract for
//      32 ms frames fed in 512-sample taps;
//   3. SileroVADModelLocator mirrors the exact SwiftPM resource bundle/model
//      path `VADWrapper.setSileroModel:` looks up (missing / empty / present);
//   4. source + pbxproj wiring guards (factory used, vad serialized on
//      vadQueue, local package linked into Minis, IOS14_NO_VAD gone from
//      the Xcode app configs).
//
// The real Silero path itself needs the iOS SDK + the prebuilt xcframework
// and is built/validated by the macOS CI (xcodebuild), not here.
//
// Run: swift src/ios/MinisTests/Standalone/VADBackendTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ok   \(label)" : "  FAIL \(label)")
    if !cond { failures += 1 }
}

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

// MARK: - 1. Compile + execute the shipping backends in the no-library config

let production = source("Shared/Compat14/Compat14VAD.swift")
check("shipping Compat14VAD.swift found", !production.isEmpty)

let harness = #"""
import Foundation

enum Log {
    static var lines: [String] = []
    static func take() -> [String] { defer { lines.removeAll() }; return lines }
}

struct AppLogger {
    let category: String
    init(subsystem: String = "com.openminis.app", category: String) { self.category = category }
    func info(_ message: @autoclosure () -> String) { Log.lines.append("INFO [\(category)] \(message())") }
    func warning(_ message: @autoclosure () -> String) { Log.lines.append("WARN [\(category)] \(message())") }
}

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ok   \(label)" : "  FAIL \(label)")
    if !cond { failures += 1 }
}

final class Recorder: NSObject, VADDelegate {
    var started = 0
    var ended = 0
    var continued = 0
    func voiceStarted() { started += 1 }
    func voiceEnded(withWavData wavData: Data!) { ended += 1 }
    func voiceDidContinue(withPCMFloat pcmFloatData: Data!) { continued += 1 }
}

func sine(count: Int, amplitude: Float, phase: inout Double) -> [Float] {
    var out = [Float](repeating: 0, count: count)
    for i in 0..<count {
        out[i] = amplitude * Float(sin(phase))
        phase += 2.0 * Double.pi * 440.0 / 48000.0
    }
    return out
}

func feed(_ backend: EnergyVADBackend, _ samples: [Float], tap: Int = 512) {
    var i = 0
    while i < samples.count {
        let n = min(tap, samples.count - i)
        backend.process(samples: Array(samples[i..<(i + n)]))
        i += n
    }
}

print("1. Factory selection in an IOS14_NO_VAD (no RealTimeCutVADLibrary) build")
Log.lines.removeAll()
let made = VoiceVADBackendFactory.makeConfigured(
    sampleRate: 48000,
    startProbability: 0.5, endProbability: 0.5,
    startTrueRatio: 0.5, endFalseRatio: 0.95,
    startFrameCount: 10, endFrameCount: 156
)
check("factory returns a backend", made != nil)
check("the only backend without the library is the energy fallback", (made as? EnergyVADBackend) != nil)
let logs = Log.take()
check("selection is logged through AppLogger", logs.contains { $0.contains("INFO [VAD] VAD backend: energy detector") })
check("no spurious failure warning in the Theos configuration", !logs.contains { $0.contains("WARN") })

print("2. EnergyVADBackend start / continue / end (32 ms frames, 512-sample taps)")
let backend = EnergyVADBackend()
let rec = Recorder()
backend.delegate = rec
backend.configure(
    sampleRate: 48000,
    startProbability: 0.5, endProbability: 0.5,
    startTrueRatio: 0.5, endFalseRatio: 0.95,
    startFrameCount: 10, endFrameCount: 156
)
var phase = 0.0
// 10 confirming frames = 10 x 1536 samples = 15360 samples = 30 taps of 512.
feed(backend, sine(count: 1536 * 10, amplitude: 0.3, phase: &phase))
check("speech start fires once after 10 confirming frames", rec.started == 1)
check("no end yet", rec.ended == 0 && rec.continued == 0)

// One more speech frame while speaking -> exactly one voiceDidContinue.
feed(backend, sine(count: 1536, amplitude: 0.3, phase: &phase))
check("voiceDidContinue fires while speaking", rec.continued == 1)

// 149 silent frames: the quiet ratio first reaches 149/156 >= 0.95 on the last.
feed(backend, [Float](repeating: 0, count: 1536 * 149))
check("speech end fires once trailing silence is confirmed", rec.ended == 1)
check("continue delivered for every speaking frame (1 speech + 149 silence)", rec.continued == 150)

// Idle silence afterwards must not start or end anything.
feed(backend, [Float](repeating: 0, count: 1536 * 10))
check("idle silence stays silent", rec.started == 1 && rec.ended == 1 && rec.continued == 150)

// 16 kHz: 32 ms frames are 512 samples; start after 10 frames, no frame drift.
let backend16 = EnergyVADBackend()
let rec16 = Recorder()
backend16.delegate = rec16
backend16.configure(
    sampleRate: 16000,
    startProbability: 0.5, endProbability: 0.5,
    startTrueRatio: 0.5, endFalseRatio: 0.95,
    startFrameCount: 10, endFrameCount: 156
)
var phase16 = 0.0
var chunk16: [Float] = []
for _ in 0..<(512 * 10) { chunk16.append(0.3 * Float(sin(phase16))); phase16 += 2.0 * Double.pi * 440.0 / 16000.0 }
// Feed in 100-sample taps to exercise partial-frame accumulation.
feed(backend16, chunk16, tap: 100)
check("16 kHz: start after 10 x 512-sample frames across partial taps", rec16.started == 1)

print("3. SileroVADModelLocator (SwiftPM resource bundle lookup)")
let fm = FileManager.default
let fakeRoot = fm.temporaryDirectory.appendingPathComponent("vadlocator_\(UUID().uuidString)")
let fakeApp = fakeRoot.appendingPathComponent("Fake.app")
let bundleDir = fakeApp.appendingPathComponent(SileroVADModelLocator.resourceBundleName)
let modelURL = bundleDir.appendingPathComponent("silero_vad_v5.onnx")
let appPlist = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>test.vad.fake.app</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleExecutable</key><string>Fake</string></dict></plist>\n"
let bundlePlist = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>test.vad.bundle</string><key>CFBundlePackageType</key><string>BNDL</string></dict></plist>\n"
do {
    try fm.createDirectory(at: bundleDir, withIntermediateDirectories: true)
    try appPlist.write(to: fakeApp.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)
    try bundlePlist.write(to: bundleDir.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)
    guard let fakeBundle = Bundle(path: fakeApp.path) else {
        check("fake app bundle loads", false)
        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
    check("missing model => unavailable", !SileroVADModelLocator.isAvailable(in: fakeBundle))
    try Data([0x08, 0x07, 0x12, 0x00]).write(to: modelURL)
    check("present non-empty model => available", SileroVADModelLocator.isAvailable(in: fakeBundle))
    check("locator returns the exact model URL",
          SileroVADModelLocator.bundledModelURL(in: fakeBundle)?.resolvingSymlinksInPath() == modelURL.resolvingSymlinksInPath())
    try Data().write(to: modelURL)
    check("empty model => unavailable", !SileroVADModelLocator.isAvailable(in: fakeBundle))
} catch {
    check("locator fixture setup (\(error))", false)
}
try? fm.removeItem(at: fakeRoot)

print("\n" + (failures == 0 ? "ALL PASSED" : "\(failures) FAILED"))
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vadbackend_\(UUID().uuidString)")
do {
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    try production.write(to: tmp.appendingPathComponent("Compat14VAD.swift"), atomically: true, encoding: .utf8)
    try harness.write(to: tmp.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)
    let exe = tmp.appendingPathComponent("vadbackend-tests").path
    let (cs, cout) = run("/usr/bin/xcrun", [
        "swiftc", "-swift-version", "5", "-D", "IOS14_NO_VAD",
        tmp.appendingPathComponent("Compat14VAD.swift").path,
        tmp.appendingPathComponent("main.swift").path,
        "-o", exe
    ])
    if cs != 0 {
        print(cout)
        check("shipping Compat14VAD.swift compiles in the IOS14_NO_VAD configuration", false)
    } else {
        check("shipping Compat14VAD.swift compiles in the IOS14_NO_VAD configuration", true)
        let (rs, rout) = run(exe, [])
        print(rout)
        check("VAD backend runtime harness exits 0", rs == 0)
    }
} catch {
    check("temp harness setup (\(error))", false)
}
try? FileManager.default.removeItem(at: tmp)

// MARK: - 2. Source + pbxproj wiring guards

print("\n4. Source and project wiring guards")
let detector = source("Providers/Voice/VoiceActivityDetector.swift")
let compat = source("Shared/Compat14/Compat14VAD.swift")
let pbx = source("Minis.xcodeproj/project.pbxproj")

check("detector creates backends through the factory",
      detector.contains("VoiceVADBackendFactory.makeConfigured("))
check("detector no longer instantiates VADWrapper directly",
      !detector.contains("VADWrapper()"))
check("detector publishes/releases the backend on vadQueue",
      detector.contains("private func installVAD(") && detector.contains("private func detachVAD()")
      && detector.contains("vadQueue.sync {"))
check("detector processes audio through the backend protocol",
      detector.contains("self?.vad?.process(samples: samples)") && !detector.contains("processAudioData(withBuffer:"))
check("vadQueue sync cannot deadlock (delegate callbacks only hop async to main)",
      detector.contains("self?.delegate?.voiceActivityDidStart()")
      && !detector.contains("DispatchQueue.main.sync"))

check("real backend module is imported only when linked",
      compat.contains("#if !IOS14_NO_VAD\nimport RealTimeCutVADLibrary\n#endif"))
check("factory guards real wrapper creation + model load with noff_try_objc",
      compat.contains("let configured = noff_try_objc {"))
check("missing model logs a warning and falls back",
      compat.contains("falling back to energy detector"))
check("Silero backend loads the v5 model once in configure",
      compat.contains("wrapper.setSileroModel(.v5)") && compat.contains("func process(samples: [Float]) {"))
check("model locator mirrors the SWIFT_PACKAGE resource lookup",
      compat.contains("RealTimeCutVADLibrary_RealTimeCutVADLibrary.bundle") && compat.contains("silero_vad_v5"))
check("energy fallback keeps the 32 ms framing and threshold ratios",
      compat.contains("0.032") && compat.contains("endFalseRatio"))

let pkg = source("../../deps/spm/RealTimeCutVADLibrary/Package.swift")
check("vendored package still exposes RealTimeCutVADLibrary",
      pkg.contains("name: \"RealTimeCutVADLibrary\"") && pkg.contains("RealTimeCutVADCXXLibrary"))

check("pbxproj adds a local package reference to the vendored VAD package",
      pbx.contains("relativePath = ../../deps/spm/RealTimeCutVADLibrary;"))
check("pbxproj links the RealTimeCutVADLibrary product into the Minis target",
      pbx.contains("E5AD000000000000000000A1 /* RealTimeCutVADLibrary in Frameworks */")
      && pbx.contains("E5AD000000000000000000A2 /* RealTimeCutVADLibrary */")
      && pbx.contains("productName = RealTimeCutVADLibrary;"))
check("Xcode app configs no longer define IOS14_NO_VAD (Theos Makefile keeps it)",
      !pbx.contains("IOS14_NO_VAD") && source("../../Makefile").contains("-DIOS14_NO_VAD"))

print("\n" + (failures == 0 ? "ALL PASSED" : "\(failures) FAILED"))
exit(failures == 0 ? 0 : 1)
