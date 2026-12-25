//
//  Compat14VAD.swift
//  VAD backends for `VoiceActivityDetector` (R19.6, iOS 16 floor).
//
//  Runtime selection:
//  * Xcode builds link the vendored `RealTimeCutVADLibrary` local package
//    (`deps/spm/RealTimeCutVADLibrary`: Silero v5 ONNX + ONNX Runtime + WebRTC
//    APM inside its prebuilt `RealTimeCutVADCXXLibrary.xcframework`, minos
//    15.6). `SileroVADBackend` is the primary backend. `VADWrapper` silently
//    assumes its resource bundle is present, so the factory first verifies
//    the exact `silero_vad_v5.onnx` the wrapper looks up. Wrapper creation and
//    model load run inside `noff_try_objc`; a missing model or an ObjC
//    exception during init logs a warning and falls back to `EnergyVADBackend`.
//  * `EnergyVADBackend` is the pure-Swift 32 ms energy detector with a tracked
//    noise floor and the same start/end ratio rules (no model files, no native
//    dependencies). It is the runtime fallback above and the only backend in
//    the Theos build, which has no SwiftPM and defines `IOS14_NO_VAD`.
//
//  Threading / lifetime: `VoiceActivityDetector` creates one backend per
//  capture; configure, delegate attach/detach, process and release are all
//  confined to its serial `vadQueue`. The Silero model is loaded once in
//  `configure` (not per audio buffer). Releasing the backend runs
//  `VADWrapper.dealloc` -> `destroy_vad_instance`, freeing the ONNX session.
//

import Foundation

#if !IOS14_NO_VAD
import RealTimeCutVADLibrary
#endif

#if IOS14_NO_VAD
/// Theos builds compile without SwiftPM, so `RealTimeCutVADLibrary` (and its
/// `VADDelegate` protocol) do not exist. This stand-in keeps the app sources
/// compiling; only `EnergyVADBackend` is used in those builds.
protocol VADDelegate: AnyObject {
    func voiceStarted()
    func voiceEnded(withWavData wavData: Data!)
    func voiceDidContinue(withPCMFloat pcmFloatData: Data!)
}
#endif

// MARK: - Backend interface

/// Backend-agnostic VAD surface used by `VoiceActivityDetector`.
/// All calls are serialized on the detector's `vadQueue`.
protocol VoiceVADBackend: AnyObject {
    var delegate: VADDelegate? { get set }

    /// One-time setup for a capture: loads the model (Silero) and applies the
    /// sample rate and detection thresholds. Never called per audio buffer.
    func configure(
        sampleRate: Double,
        startProbability: Float,
        endProbability: Float,
        startTrueRatio: Float,
        endFalseRatio: Float,
        startFrameCount: Int32,
        endFrameCount: Int32
    )

    /// Feeds mono Float32 PCM at the sample rate passed to `configure`.
    func process(samples: [Float])
}

// MARK: - Bundled model check

/// Locates the Silero model exactly the way `RealTimeCutVADLibrary`'s
/// `VADWrapper.setSileroModel:` does under SwiftPM (`SWIFT_PACKAGE`):
/// `<main bundle resourceURL>/RealTimeCutVADLibrary_RealTimeCutVADLibrary.bundle/silero_vad_v5.onnx`.
enum SileroVADModelLocator {
    static let resourceBundleName = "RealTimeCutVADLibrary_RealTimeCutVADLibrary.bundle"
    static let modelResourceName = "silero_vad_v5"
    static let modelResourceExtension = "onnx"

    static func bundledModelURL(in mainBundle: Bundle = .main) -> URL? {
        // The App Store / TrollStore layout keeps the SwiftPM resource bundle
        // next to the main executable (mainBundle.bundleURL). On macOS the
        // resourceURL property can point at Contents/Resources, and a synthetic
        // test bundle has no macOS Contents layout at all, so check both roots
        // and the nested bundle directly before consulting Bundle(url:).
        let fm = FileManager.default
        let fileName = "\(modelResourceName).\(modelResourceExtension)"
        var directories: [URL] = []
        var seen = Set<String>()
        func add(_ url: URL?) {
            guard let url, seen.insert(url.standardizedFileURL.path).inserted else { return }
            directories.append(url)
        }
        add(mainBundle.bundleURL.appendingPathComponent(resourceBundleName, isDirectory: true))
        add(mainBundle.resourceURL?.appendingPathComponent(resourceBundleName, isDirectory: true))
        add(mainBundle.url(forResource: "RealTimeCutVADLibrary_RealTimeCutVADLibrary", withExtension: "bundle"))
        for directory in directories {
            let direct = directory.appendingPathComponent(fileName)
            if fm.fileExists(atPath: direct.path) { return direct }
            if let resources = Bundle(url: directory),
               let nested = resources.url(forResource: modelResourceName, withExtension: modelResourceExtension),
               fm.fileExists(atPath: nested.path) {
                return nested
            }
        }
        return nil
    }

    /// True when the model file exists and is non-empty. The library has no
    /// error return for a missing or corrupt model, so this precondition is
    /// the factory's only safe initialization check before creating the wrapper.
    static func isAvailable(in mainBundle: Bundle = .main) -> Bool {
        guard let url = bundledModelURL(in: mainBundle),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.int64Value, size > 0 else { return false }
        return true
    }
}

// MARK: - Silero backend (RealTimeCutVADLibrary)

#if !IOS14_NO_VAD
/// Primary backend: Silero VAD v5 through RealTimeCutVADLibrary's ObjC
/// wrapper. Like the wrapper, it is not thread-safe by itself; the detector
/// calls it only on its serial `vadQueue`.
final class SileroVADBackend: VoiceVADBackend {
    private let wrapper: VADWrapper

    init() {
        wrapper = VADWrapper()
    }

    var delegate: VADDelegate? {
        get { wrapper.delegate }
        set { wrapper.delegate = newValue }
    }

    func configure(
        sampleRate: Double,
        startProbability: Float,
        endProbability: Float,
        startTrueRatio: Float,
        endFalseRatio: Float,
        startFrameCount: Int32,
        endFrameCount: Int32
    ) {
        wrapper.setSileroModel(.v5)
        wrapper.setSamplerate(Self.sampleRateEnum(for: sampleRate))
        wrapper.setThresholdWithVadStartDetectionProbability(
            startProbability,
            vadEndDetectionProbability: endProbability,
            voiceStartVadTrueRatio: startTrueRatio,
            voiceEndVadFalseRatio: endFalseRatio,
            voiceStartFrameCount: startFrameCount,
            voiceEndFrameCount: endFrameCount
        )
    }

    func process(samples: [Float]) {
        guard !samples.isEmpty else { return }
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            wrapper.processAudioData(withBuffer: base, count: UInt(buffer.count))
        }
    }

    private static func sampleRateEnum(for sampleRate: Double) -> SL {
        switch Int(sampleRate) {
        case 48000: return .SAMPLERATE_48
        case 24000: return .SAMPLERATE_24
        case 16000: return .SAMPLERATE_16
        case 8000:  return .SAMPLERATE_8
        default:    return .SAMPLERATE_48  // engine input is typically 48 kHz
        }
    }
}
#endif

// MARK: - Energy fallback backend

/// Fallback VAD implementing the same interface as `VADWrapper`: a 32 ms
/// energy detector with a tracked noise floor and the same start/end ratio
/// rules, reading samples after the detector's noise-gated AGC. Used when the
/// real library is not linked (Theos) or its model resource is unavailable or
/// fails to initialize, so voice segments and recognition still work with
/// less robustness than Silero in noisy rooms.
final class EnergyVADBackend: VoiceVADBackend {
    weak var delegate: VADDelegate?

    private var sampleRate: Double = 48000
    private var startProbability: Float = 0.5
    private var endProbability: Float = 0.5
    private var startTrueRatio: Float = 0.5
    private var endFalseRatio: Float = 0.95
    private var startFrameCount = 10
    private var endFrameCount = 156

    private var pending: [Float] = []
    private var history: [Float] = []
    private var speaking = false
    private var noiseFloor: Float = 0.003

    func configure(
        sampleRate: Double,
        startProbability: Float,
        endProbability: Float,
        startTrueRatio: Float,
        endFalseRatio: Float,
        startFrameCount: Int32,
        endFrameCount: Int32
    ) {
        self.sampleRate = sampleRate > 0 ? sampleRate : 48000
        self.startProbability = startProbability
        self.endProbability = endProbability
        self.startTrueRatio = startTrueRatio
        self.endFalseRatio = endFalseRatio
        self.startFrameCount = max(1, Int(startFrameCount))
        self.endFrameCount = max(1, Int(endFrameCount))
    }

    func process(samples: [Float]) {
        guard !samples.isEmpty else { return }
        pending.append(contentsOf: samples)
        let frameSize = max(1, Int(sampleRate * 0.032))
        while pending.count >= frameSize {
            let frame = Array(pending.prefix(frameSize))
            pending.removeFirst(frameSize)
            process(frame: frame)
        }
    }

    private func process(frame: [Float]) {
        var sumSq: Float = 0
        for s in frame { sumSq += s * s }
        let rms = sqrt(sumSq / Float(frame.count))

        // Level above the noise floor: +6 dB reads as 0, +18 dB as 1. A hard
        // minimum keeps a dead-quiet room's floor from turning breaths into speech.
        let ratioDB = 20 * log10f(max(rms, 1e-6) / max(noiseFloor, 1e-6))
        var probability = min(1, max(0, (ratioDB - 6) / 12))
        if rms < 0.008 { probability = 0 }

        // Floor follows quiet frames outside speech: down fast, up slowly.
        if !speaking, probability < 0.2 {
            let rate: Float = rms < noiseFloor ? 0.1 : 0.01
            noiseFloor += (rms - noiseFloor) * rate
            noiseFloor = max(0.0005, min(0.02, noiseFloor))
        }

        history.append(probability)
        let keep = max(startFrameCount, endFrameCount)
        if history.count > keep { history.removeFirst(history.count - keep) }

        if !speaking {
            guard history.count >= startFrameCount else { return }
            let recent = history.suffix(startFrameCount)
            let hits = recent.filter { $0 >= startProbability }.count
            if Float(hits) / Float(startFrameCount) >= startTrueRatio {
                speaking = true
                delegate?.voiceStarted()
            }
        } else {
            delegate?.voiceDidContinue(withPCMFloat: frame.withUnsafeBytes { Data($0) })
            guard history.count >= endFrameCount else { return }
            let recent = history.suffix(endFrameCount)
            let quiet = recent.filter { $0 < endProbability }.count
            if Float(quiet) / Float(endFrameCount) >= endFalseRatio {
                speaking = false
                history.removeAll(keepingCapacity: true)
                delegate?.voiceEnded(withWavData: Data())
            }
        }
    }
}

// MARK: - Selection with runtime fallback

enum VoiceVADBackendFactory {
    /// Builds and configures the best available backend:
    /// 1. `SileroVADBackend` when linked and its bundled v5 model is present
    ///    (creation + model load guarded by `noff_try_objc`);
    /// 2. `EnergyVADBackend` otherwise, with the reason logged via AppLogger.
    static func makeConfigured(
        sampleRate: Double,
        startProbability: Float,
        endProbability: Float,
        startTrueRatio: Float,
        endFalseRatio: Float,
        startFrameCount: Int32,
        endFrameCount: Int32,
        logger: AppLogger = AppLogger(category: "VAD"),
        bundle: Bundle = .main
    ) -> (any VoiceVADBackend)? {
        #if !IOS14_NO_VAD
        if SileroVADModelLocator.isAvailable(in: bundle) {
            var real: SileroVADBackend?
            let configured = noff_try_objc {
                let backend = SileroVADBackend()
                backend.configure(
                    sampleRate: sampleRate,
                    startProbability: startProbability,
                    endProbability: endProbability,
                    startTrueRatio: startTrueRatio,
                    endFalseRatio: endFalseRatio,
                    startFrameCount: startFrameCount,
                    endFrameCount: endFrameCount
                )
                real = backend
            }
            if configured, let real {
                logger.info("VAD backend: Silero v5 (RealTimeCutVADLibrary)")
                return real
            }
            logger.warning("VAD backend: RealTimeCutVADLibrary failed to initialize — falling back to energy detector")
        } else {
            logger.warning("VAD backend: Silero v5 model missing from bundle (\(SileroVADModelLocator.resourceBundleName)) — falling back to energy detector")
        }
        #else
        logger.info("VAD backend: energy detector (IOS14_NO_VAD build without RealTimeCutVADLibrary)")
        #endif

        let fallback = EnergyVADBackend()
        fallback.configure(
            sampleRate: sampleRate,
            startProbability: startProbability,
            endProbability: endProbability,
            startTrueRatio: startTrueRatio,
            endFalseRatio: endFalseRatio,
            startFrameCount: startFrameCount,
            endFrameCount: endFrameCount
        )
        return fallback
    }
}
