import Foundation
import AVFoundation

enum R29voice41TransportError: LocalizedError {
    case invalidOfficialProvider, missingAPIKey, microphoneDenied, server(String), disconnected
    var errorDescription: String? {
        switch self {
        case .invalidOfficialProvider: return "实时语音仅支持官方 OpenAI API Key 实例。"
        case .missingAPIKey: return "该 OpenAI 实例没有可用的 API Key。"
        case .microphoneDenied: return "请在系统设置中允许 Minis 使用麦克风。"
        case .server(let message): return message
        case .disconnected: return "实时语音连接已断开。"
        }
    }
}

/// Official OpenAI Realtime WebSocket transport. It never accepts arbitrary base URLs.
private final class R29voice41RedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class R29voice41Transport: @unchecked Sendable {
    private let socket: URLSessionWebSocketTask
    private let session: URLSession
    private let redirectGuard = R29voice41RedirectGuard()
    private let lock = NSLock()
    private var closed = false
    private var muted = false
    private let audioWork = DispatchQueue(label: "minis.call.convert")
    private let slots = DispatchSemaphore(value: 4)
    private let encoder = R29voice41PCMEncoder()
    private var audioQueue: [Data] = []
    private var audioSending = false
    private let maxAudioQueueFrames = 8
    var onEvent: (@Sendable ([String: Any]) -> Void)?
    var onFailure: (@Sendable (Error) -> Void)?

    init(apiKey: String, model: String) throws {
        guard let url = URL(string: "wss://api.openai.com/v1/realtime?model=\(model.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? model)") else { throw R29voice41TransportError.disconnected }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60
        session = URLSession(configuration: config, delegate: redirectGuard, delegateQueue: nil)
        socket = session.webSocketTask(with: request)
    }

    func connect(voice: String, language: String, tone: String) async throws {
        socket.resume()
        try await waitForSessionReady()
        let languageRule = language == "auto" ? "Match the speaker’s language." : "Speak in " + language + "."
        let update: [String: Any] = ["type": "session.update", "session": [
            "type": "realtime",
            "instructions": "You are a voice assistant. You cannot operate this device. Never claim to have executed a task. " + languageRule + " Use a " + tone + " speaking style.",
            "output_modalities": ["audio"],
            "audio": [
                "input": ["format": ["type": "audio/pcm", "rate": 24000], "transcription": ["model": "gpt-4o-mini-transcribe"], "turn_detection": ["type": "server_vad", "create_response": true, "interrupt_response": true]],
                "output": ["format": ["type": "audio/pcm", "rate": 24000], "voice": voice]
            ]
        ]]
        try await send(update)
        try await waitForSessionReady("session.updated")
        receiveLoop()
    }

    private func waitForSessionReady(_ expected: String = "session.created") async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            try Task.checkCancellation()
            let message = try await socket.receive()
            guard case .string(let text) = message, let data = text.data(using: .utf8),
                  let event = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            if type == expected { return }
            if type == "error" {
                let detail = "实时通话请求被拒绝，请检查模型权限和余额。"
                throw R29voice41TransportError.server(detail)
            }
        }
        throw R29voice41TransportError.server("Realtime 握手超时。")
    }

    func appendAudio(_ pcm16: Data) {
        guard !pcm16.isEmpty else { return }
        lock.lock()
        guard !closed, !muted else { lock.unlock(); return }
        if audioQueue.count == maxAudioQueueFrames { audioQueue.removeFirst() }
        audioQueue.append(pcm16)
        let startSending = !audioSending
        if startSending { audioSending = true }
        lock.unlock()
        if startSending { Task { await drainAudioQueue() } }
    }
    private func drainAudioQueue() async {
        while true {
            lock.lock()
            guard !closed, !audioQueue.isEmpty else { audioQueue.removeAll(); audioSending = false; lock.unlock(); return }
            let frame = audioQueue.removeFirst()
            lock.unlock()
            do { try await send(["type": "input_audio_buffer.append", "audio": frame.base64EncodedString()]) }
            catch { lock.lock(); audioQueue.removeAll(); audioSending = false; lock.unlock(); onFailure?(error); return }
        }
    }
    func setMuted(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        muted = value
        if value { audioQueue.removeAll() }
    }
    func capture(_ input: AVAudioPCMBuffer) {
        guard slots.wait(timeout: .now()) == .success else { return }
        lock.lock(); let permitted = !muted && !closed; lock.unlock()
        guard permitted, let frame = R29voice41RawAudioFrame.copy(input) else { slots.signal(); return }
        audioWork.async { [self] in
            defer { slots.signal() }
            guard let buffer = frame.makePCMBuffer(), let pcm = encoder.encode(buffer) else { return }
            appendAudio(pcm)
        }
    }
    func close() {
        lock.lock(); let shouldClose = !closed; closed = true; lock.unlock()
        if shouldClose { lock.lock(); audioQueue.removeAll(); lock.unlock(); socket.cancel(with: .normalClosure, reason: nil); session.invalidateAndCancel() }
    }
    private func send(_ object: [String: Any]) async throws {
        guard JSONSerialization.isValidJSONObject(object) else { throw R29voice41TransportError.disconnected }
        let data = try JSONSerialization.data(withJSONObject: object)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }
    private func receiveLoop() {
        socket.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.lock.lock(); let wasClosed = self.closed; self.lock.unlock()
                if !wasClosed { self.onFailure?(error) }
            case .success(let message):
                if case .string(let text) = message, let data = text.data(using: .utf8),
                   let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let type = event["type"] as? String, type == "error" || type.hasSuffix(".error") {
                        let detail = "实时通话请求被拒绝，请检查模型权限和余额。"
                        self.onFailure?(R29voice41TransportError.server(detail))
                    } else { self.onEvent?(event) }
                }
                self.receiveLoop()
            }
        }
    }
}

/// Converts captured mic buffers to 24-kHz mono PCM16 frames for Realtime.
final class R29voice41PCMEncoder {
    private let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: true)!
    func encode(_ input: AVAudioPCMBuffer) -> Data? {
        guard let converter = AVAudioConverter(from: input.format, to: outputFormat) else { return nil }
        let ratio = 24000.0 / input.format.sampleRate
        let capacity = AVAudioFrameCount(max(1, ceil(Double(input.frameLength) * ratio))) + 8
        guard let converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }
        var supplied = false
        let status = converter.convert(to: converted, error: nil) { _, outStatus in
            if supplied { outStatus.pointee = .noDataNow; return nil }
            supplied = true; outStatus.pointee = .haveData; return input
        }
        guard status != .error, let bytes = converted.int16ChannelData?[0] else { return nil }
        return Data(bytes: bytes, count: Int(converted.frameLength) * MemoryLayout<Int16>.size)
    }
}

/// Immutable copy made inside the realtime input callback; conversion happens off-thread.
final class R29voice41RawAudioFrame {
    let format: AVAudioFormat
    let frameLength: AVAudioFrameCount
    let bytes: [Data]
    private init(format: AVAudioFormat, frameLength: AVAudioFrameCount, bytes: [Data]) {
        self.format = format; self.frameLength = frameLength; self.bytes = bytes
    }
    static func copy(_ buffer: AVAudioPCMBuffer) -> R29voice41RawAudioFrame? {
        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        var copies: [Data] = []
        for buffer in list {
            guard let pointer = buffer.mData, buffer.mDataByteSize > 0 else { return nil }
            copies.append(Data(bytes: pointer, count: Int(buffer.mDataByteSize)))
        }
        guard !copies.isEmpty else { return nil }
        return R29voice41RawAudioFrame(format: buffer.format, frameLength: buffer.frameLength, bytes: copies)
    }
    func makePCMBuffer() -> AVAudioPCMBuffer? {
        guard let result = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength),
              result.mutableAudioBufferList.pointee.mNumberBuffers == UInt32(bytes.count) else { return nil }
        result.frameLength = frameLength
        let list = UnsafeMutableAudioBufferListPointer(result.mutableAudioBufferList)
        for index in list.indices {
            guard bytes[index].count <= Int(list[index].mDataByteSize), let dst = list[index].mData else { return nil }
            bytes[index].copyBytes(to: dst.assumingMemoryBound(to: UInt8.self), count: bytes[index].count)
            list[index].mDataByteSize = UInt32(bytes[index].count)
        }
        return result
    }
}
