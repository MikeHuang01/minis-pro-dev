import XCTest
@testable import Minis

/// [R19.6][T-vad-real-backend] Runtime selection for the voice-input VAD.
///
/// The host app links `RealTimeCutVADLibrary` (Silero v5); these tests check
/// that its SwiftPM resource bundle really made it into the app and that the
/// factory picks the real backend, while a bundle without the model selects
/// the energy fallback instead. The energy detector's frame/callback contract
/// is exercised without UIKit by `MinisTests/Standalone/VADBackendTests.swift`.
final class VADBackendSelectionTests: XCTestCase {

    private func makeBackend(bundle: Bundle? = nil) -> (any VoiceVADBackend)? {
        if let bundle {
            return VoiceVADBackendFactory.makeConfigured(
                sampleRate: 48000,
                startProbability: 0.5,
                endProbability: 0.5,
                startTrueRatio: 0.5,
                endFalseRatio: 0.95,
                startFrameCount: 10,
                endFrameCount: 156,
                bundle: bundle
            )
        }
        return VoiceVADBackendFactory.makeConfigured(
            sampleRate: 48000,
            startProbability: 0.5,
            endProbability: 0.5,
            startTrueRatio: 0.5,
            endFalseRatio: 0.95,
            startFrameCount: 10,
            endFrameCount: 156
        )
    }

    func testSileroModelShipsInTheAppBundle() {
        // In a hosted XCTest run Bundle.main is MinisTestHost.app, while the
        // SwiftPM resource bundle is copied beside the test code in
        // MinisTests.xctest (confirmed in the build log), exactly as it is
        // copied into Minis.app for the shipping app. Query the bundle that
        // contains this test class, not the test runner host.
        let testBundle = Bundle(for: VADBackendSelectionTests.self)
        XCTAssertTrue(
            SileroVADModelLocator.isAvailable(in: testBundle),
            "silero_vad_v5.onnx must be copied into \(SileroVADModelLocator.resourceBundleName) inside the product/test bundle"
        )
    }

    func testFactorySelectsRealSileroBackendWhenLinked() {
        let backend = makeBackend(bundle: Bundle(for: VADBackendSelectionTests.self))
        XCTAssertNotNil(backend)
        XCTAssertTrue(
            (backend as? SileroVADBackend) != nil,
            "the Xcode app build must use RealTimeCutVADLibrary's Silero backend, not the energy fallback"
        )
    }

    func testFactoryFallsBackToEnergyWhenModelResourceIsMissing() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vad-missing-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>CFBundleIdentifier</key><string>test.vad.empty</string><key>CFBundlePackageType</key><string>BNDL</string></dict></plist>
        """
        try plist.write(to: dir.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)
        // The bundle directory exists but the .onnx model file does not.
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(SileroVADModelLocator.resourceBundleName, isDirectory: true),
            withIntermediateDirectories: true
        )
        let bundle = try XCTUnwrap(Bundle(path: dir.path), "temp resource bundle must load")
        XCTAssertFalse(SileroVADModelLocator.isAvailable(in: bundle))
        let backend = makeBackend(bundle: bundle)
        XCTAssertTrue(
            (backend as? EnergyVADBackend) != nil,
            "a missing Silero model must fall back to the energy detector instead of failing voice input"
        )
    }
}
