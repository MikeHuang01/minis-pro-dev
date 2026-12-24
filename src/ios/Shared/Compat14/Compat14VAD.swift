//
//  Compat14VAD.swift
//  Energy-detector VAD backend used when `IOS14_NO_VAD` is defined.
//
//  Current shipping state (iOS 16.0 app floor):
//  * Every Xcode app config sets `SWIFT_ACTIVE_COMPILATION_CONDITIONS =
//    "IOS14_NO_VAD $(inherited)"` and the Theos build passes `-DIOS14_NO_VAD`.
//  * `VoiceActivityDetector` imports `RealTimeCutVADLibrary` only under
//    `#if !IOS14_NO_VAD`; that import path is inactive in every shipping build.
//  * The real-time library package is vendored but not a target dependency. Its
//    prebuilt `RealTimeCutVADCXXLibrary.xcframework` has MinimumOSVersion 15.6,
//    so it can load on iOS 16+, but enabling it still requires wiring the
//    package/product/embed phase and verifying the strip script on Mac/device.
//
//  The code below is NOT a dead stub: `VoiceActivityDetector` instantiates
//  `VADWrapper` and feeds it mic audio on every shipping target. It implements
//  the library's interface as a 32 ms energy detector with a tracked noise
//  floor and the same start/end ratio rules, reading samples after the
//  detector's noise-gated AGC. Voice segments and recognition work, with less
//  robustness than Silero in noisy rooms.
//
//  Upgrade path: add `RealTimeCutVADLibrary` to the app target, verify the
//  embed/strip phase on macOS, remove `IOS14_NO_VAD` from Xcode and Makefile,
//  and run a mic smoke test on device. Keep the `#if IOS14_NO_VAD` guard until
//  that build change lands so the two Wrapper definitions cannot collide.
//

#if IOS14_NO_VAD
import Foundation

/// Stand-in for the library's sample-rate enum (`SL`).
enum SL {
    case SAMPLERATE_48
    case SAMPLERATE_24
    case SAMPLERATE_16
    case SAMPLERATE_8
}

/// Stand-in for the library's Silero model enum. Only `.v5` is ever named.
enum Compat14SileroModel {
    case v5
}

/// Stand-in for the library's delegate protocol, same requirements.
/// `VoiceActivityDetector` implements them in VoiceActivityDetector.swift.
protocol VADDelegate: AnyObject {
    func voiceStarted()
    func voiceEnded(withWavData wavData: Data!)
    func voiceDidContinue(withPCMFloat pcmFloatData: Data!)
}

/// Stand-in for `VADWrapper`: an energy detector. Called on one serial queue
/// (`VoiceActivityDetector.vadQueue`), like the real library.
final class VADWrapper {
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

    init?() {}

    func setSileroModel(_ model: Compat14SileroModel) {}

    func setSamplerate(_ rate: SL) {
        switch rate {
        case .SAMPLERATE_48: sampleRate = 48000
        case .SAMPLERATE_24: sampleRate = 24000
        case .SAMPLERATE_16: sampleRate = 16000
        case .SAMPLERATE_8: sampleRate = 8000
        }
    }

    func setThresholdWithVadStartDetectionProbability(
        _ startProbability: Float,
        vadEndDetectionProbability: Float,
        voiceStartVadTrueRatio: Float,
        voiceEndVadFalseRatio: Float,
        voiceStartFrameCount: Int32,
        voiceEndFrameCount: Int32
    ) {
        self.startProbability = startProbability
        endProbability = vadEndDetectionProbability
        startTrueRatio = voiceStartVadTrueRatio
        endFalseRatio = voiceEndVadFalseRatio
        startFrameCount = max(1, Int(voiceStartFrameCount))
        endFrameCount = max(1, Int(voiceEndFrameCount))
    }

    func processAudioData(withBuffer buffer: UnsafePointer<Float>?, count: UInt) {
        guard let buffer, count > 0 else { return }
        pending.append(contentsOf: UnsafeBufferPointer(start: buffer, count: Int(count)))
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
#endif
