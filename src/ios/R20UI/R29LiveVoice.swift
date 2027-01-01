import SwiftUI
import AVFoundation
import Combine

enum R29VoiceCallState: Equatable { case idle, connecting, active, paused, ended, failed }

/// Audio deltas may arrive much faster than the speaker plays them. Count idle
/// time from hardware playback completion, not the last network packet.
struct R30CallIdleClock {
    static let options = [60, 120, 300]
    let timeout: Int
    private var lastActivity: TimeInterval = 0
    private var generation: UInt64 = 0
    private var pending = 0

    init(seconds: Int) { timeout = Self.options.contains(seconds) ? seconds : 120 }

    mutating func touch(_ now: TimeInterval) { lastActivity = now }

    mutating func scheduled() -> UInt64 {
        pending += 1
        return generation
    }

    mutating func played(_ token: UInt64, at now: TimeInterval) {
        guard generation == token, pending > 0 else { return }
        pending -= 1
        if pending == 0 { touch(now) }
    }

    mutating func interrupt(at now: TimeInterval) {
        generation &+= 1
        pending = 0
        touch(now)
    }

    func remaining(at now: TimeInterval) -> TimeInterval {
        // A pending buffer can only extend the deadline. Recheck no earlier
        // than one full timeout rather than polling the audio engine.
        guard pending == 0 else { return TimeInterval(timeout) }
        return max(0, TimeInterval(timeout) - (now - lastActivity))
    }
}

/// A live call backed only by an official OpenAI provider instance. Transcript data is memory-only.
@MainActor
final class R29LiveVoiceSession: ObservableObject {
    @Published private(set) var state: R29VoiceCallState = .idle
    @Published private(set) var isStarting = false
    @Published private(set) var transcript = ""
    @Published private(set) var errorMessage: String?
    @Published private(set) var isMuted = false
    @Published private(set) var speakerEnabled = true
    let callID = UUID()
    private(set) var startedAt: Date?
    private let instanceID: String
    private let model: String
    private var transport: R29voice41Transport?
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var observers: [NSObjectProtocol] = []
    private var responseText = ""
    private var completedTranscript = ""
    private var shuttingDown = false

    private let voice: String
    private let language: String
    private let tone: String
    private let volume: Float
    private let pauseWhenIdle: Bool
    private var idleTask: Task<Void, Never>?
    private var idleClock: R30CallIdleClock
    init(instanceID: String, model: String, voice: String, language: String, tone: String, volume: Float, pauseWhenIdle: Bool, idleSeconds: Int = 120) {
        self.idleClock = R30CallIdleClock(seconds: idleSeconds)
        self.instanceID = instanceID; self.model = model
        self.voice = voice; self.language = language; self.tone = tone
        self.volume = min(1, max(0, volume)); self.pauseWhenIdle = pauseWhenIdle
    }
    private func trackSilence() {
        guard pauseWhenIdle else { return }
        idleTask?.cancel()
        idleClock.touch(ProcessInfo.processInfo.systemUptime)
        idleTask = Task { [weak self] in
            while !Task.isCancelled, self?.state == .active {
                guard let delay = self?.idleClock.remaining(at: ProcessInfo.processInfo.systemUptime) else { return }
                guard delay > 0 else { self?.pause(); return }
                do { try await Task.sleep(nanoseconds: UInt64((delay * 1_000_000_000).rounded(.up))) }
                catch { return }
            }
        }
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    func startFromUI() async {
        do { try await start() } catch {
            errorMessage = error.localizedDescription
            if state == .idle || state == .connecting { state = .failed }
            isStarting = false
        }
    }

    func start() async throws {
        guard state == .idle, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        guard let instance = ProviderConfigStore.shared.instance(for: instanceID), instance.isEnabled,
              instance.providerType == .openAI, instance.credentialType == .apiKey,
              instance.effectiveCustomBaseURL == nil, !instance.azureMode,
              ["gpt-realtime", "gpt-realtime-mini"].contains(model),
              let apiKey = ProviderKeychainHelper.loadAPIKey(instanceId: instanceID, caller: "R29LiveVoiceSession.start"), !apiKey.isEmpty else {
            throw R29voice41TransportError.invalidOfficialProvider
        }
        guard await VoiceActivityDetector.requestMicrophonePermission() else { throw R29voice41TransportError.microphoneDenied }

        guard state == .idle else { throw CancellationError() }
        state = .connecting
        try Task.checkCancellation()
        guard !shuttingDown, transport == nil else { throw CancellationError() }
        guard AudioSessionCoordinator.shared.beginAndWait(.liveCall), AudioSessionCoordinator.lastApplyError == nil else {
            AudioSessionCoordinator.shared.end(.liveCall); state = .failed; isStarting = false
            throw R29voice41TransportError.server("无法启动通话音频会话。")
        }
        do {
            let wire = try R29voice41Transport(apiKey: apiKey, model: model)
            transport = wire
            wire.onEvent = { [weak self] event in Task { @MainActor in self?.receive(event) } }
            wire.onFailure = { [weak self] error in Task { @MainActor in self?.fail(error) } }
            try await wire.connect(voice: voice, language: language, tone: tone)
            try Task.checkCancellation()
            guard state == .connecting, transport === wire else { wire.close(); return }
            try startAudioEngine()
            state = .active
            startedAt = Date()
            trackSilence()
            let expectedID = callID
            R29CallControlBridge.install(callID: expectedID) { [weak self] action in
                guard let self, self.callID == expectedID else { return }
                switch action { case .pause: self.pause(); case .resume: self.resume(); case .end: self.stop() }
            }
            if #available(iOS 16.1, *), let startedAt {
                do { try await R29CallActivityController.start(callID: callID, startedAt: startedAt, status: .active) }
                catch { errorMessage = error.localizedDescription }
            }
            guard state == .active else { return }
            isStarting = false
            installObservers()
        } catch { isStarting = false; fail(error); throw error }
    }

    func pause() {
        guard state == .active else { return }
        idleTask?.cancel()
        transport?.setMuted(true)
        state = .paused; engine?.pause(); player?.pause()
        if #available(iOS 16.1, *) { Task { await updateActivity(.paused) } }
    }
    func resume() {
        guard state == .paused else { return }
        do {
            guard AudioSessionCoordinator.shared.beginAndWait(.liveCall), AudioSessionCoordinator.lastApplyError == nil else { throw R29voice41TransportError.server("音频会话恢复失败。") }
            try engine?.start(); player?.play(); state = .active; transport?.setMuted(isMuted); trackSilence()
            if #available(iOS 16.1, *) { Task { await updateActivity(.active) } }
        } catch { fail(error) }
    }
    func stop() {
        guard state != .ended, !shuttingDown else { return }
        idleTask?.cancel()
        shuttingDown = true; state = .ended
        engine?.inputNode.removeTap(onBus: 0); engine?.stop(); player?.stop(); transport?.close()
        AudioSessionCoordinator.shared.end(.liveCall)
        R29CallControlBridge.uninstall(callID: callID)
        if #available(iOS 16.1, *) { Task { await R29CallActivityController.end(callID: callID, status: .ended) } }
        engine = nil; player = nil; transport = nil; responseText = ""
        removeObservers(); shuttingDown = false
    }
    func interrupt() {
        idleClock.interrupt(at: ProcessInfo.processInfo.systemUptime)
        player?.stop()
        if state == .active { player?.play() }
    }
    func toggleMute() { isMuted.toggle(); transport?.setMuted(isMuted || state != .active) }
    func toggleSpeaker() {
        speakerEnabled.toggle()
        AudioSessionCoordinator.shared.setLiveCallSpeaker(speakerEnabled)
    }

    /// Call only after explicit user action; returned text is meant for current conversation handoff.
    func handoffToConversation() -> String? {
        let value = completedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func startAudioEngine() throws {
        let audio = AVAudioEngine(), output = AVAudioPlayerNode()
        audio.attach(output)
        guard let playbackFormat = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1) else { throw R29voice41TransportError.disconnected }
        audio.connect(output, to: audio.mainMixerNode, format: playbackFormat)
        let input = audio.inputNode, format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { throw R29voice41TransportError.microphoneDenied }
        guard let wire = transport else { throw R29voice41TransportError.disconnected }
        input.installTap(onBus: 0, bufferSize: 960, format: format) { [weak wire] buffer, _ in
            wire?.capture(buffer)
        }
        output.volume = volume
        try audio.start(); output.play(); engine = audio; player = output
    }
    private func receive(_ event: [String: Any]) {
        guard state == .active else { return }
        let type = event["type"] as? String ?? ""
        // Transport bookkeeping (e.g. rate-limit updates) is not conversation.
        if type.hasPrefix("response.") || type.hasPrefix("input_audio_buffer.speech_") ||
            type == "conversation.item.input_audio_transcription.completed" {
            idleClock.touch(ProcessInfo.processInfo.systemUptime)
        }
        switch type {
        case "response.output_audio.delta", "response.audio.delta":
            if let encoded = event["delta"] as? String, let bytes = Data(base64Encoded: encoded) { playPCM(bytes) }
        case "response.output_audio_transcript.delta", "response.audio_transcript.delta":
            if let delta = event["delta"] as? String { responseText += delta; transcript = completedTranscript + (completedTranscript.isEmpty ? "" : "\n") + "Minis：" + responseText }
        case "conversation.item.input_audio_transcription.completed":
            if let text = event["transcript"] as? String, !text.isEmpty {
                if !completedTranscript.isEmpty { completedTranscript += "\n" }; completedTranscript += "你：" + text
                transcript = completedTranscript; responseText = ""
            }
        case "response.output_audio_transcript.done", "response.audio_transcript.done":
            if let text = event["transcript"] as? String, !text.isEmpty {
                if !completedTranscript.isEmpty { completedTranscript += "\n" }; completedTranscript += "Minis：" + text
                responseText = ""; transcript = completedTranscript
            }
        case "input_audio_buffer.speech_started": interrupt()
        default: break
        }
    }
    private func playPCM(_ data: Data) {
        guard state == .active, data.count >= 2, data.count <= 2_000_000, data.count.isMultiple(of: 2), let player else { return }
        let count = AVAudioFrameCount(data.count / 2)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count), let dst = buffer.floatChannelData?[0] else { return }
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for i in 0..<Int(count) {
                let v = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                dst[i] = Float(Int16(littleEndian: v)) / 32768
            }
        }
        buffer.frameLength = count
        guard pauseWhenIdle else { player.scheduleBuffer(buffer); return }
        let token = idleClock.scheduled()
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .active || self.state == .paused else { return }
                self.idleClock.played(token, at: ProcessInfo.processInfo.systemUptime)
            }
        }
    }
    private func installObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt, let kind = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            Task { @MainActor in
                guard kind == .began, let self, self.state == .active else { return }
                self.pause()

            }
        })
    }
    private func removeObservers() { observers.forEach(NotificationCenter.default.removeObserver); observers.removeAll() }
    private func fail(_ error: Error) {
        guard state != .ended else { return }
        idleTask?.cancel()
        errorMessage = error.localizedDescription; state = .failed
        engine?.inputNode.removeTap(onBus: 0); engine?.stop(); player?.stop(); transport?.close()
        AudioSessionCoordinator.shared.end(.liveCall); R29CallControlBridge.uninstall(callID: callID); removeObservers()
        if #available(iOS 16.1, *) { Task { await R29CallActivityController.end(callID: callID, status: .failed) } }
        engine = nil; player = nil; transport = nil
    }
    @available(iOS 16.1, *)
    private func updateActivity(_ status: R29CallActivityAttributes.ContentState.Status) async {
        await R29CallActivityController.update(callID: callID, status: status)
    }
}

struct R29LiveVoicePanel: View {
    @ObservedObject var session: R29LiveVoiceSession
    var onHandoff: ((String) -> Void)?
    var body: some View {
        VStack(spacing: 20) {
            Text(title).font(.title2.bold())
            ScrollView { Text(session.transcript.isEmpty ? "对话转录仅暂存于此面板；结束后可选择交回当前对话。" : session.transcript)
                .frame(maxWidth: .infinity, alignment: .leading).padding() }
                .frame(maxHeight: 260).background(.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 16))
            if let error = session.errorMessage { Text(error).foregroundStyle(.red) }
            HStack(spacing: 14) {
                Button { session.toggleMute() } label: { Label(session.isMuted ? "取消静音" : "静音", systemImage: session.isMuted ? "mic.slash.fill" : "mic.fill") }
                Button { session.toggleSpeaker() } label: { Label("扬声器", systemImage: session.speakerEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill") }
                Button { if session.state == .paused { session.resume() } else { session.pause() } } label: { Label(session.state == .paused ? "继续" : "暂停", systemImage: session.state == .paused ? "play.fill" : "pause.fill") }
                Button(role: .destructive) { session.stop() } label: { Label("结束", systemImage: "phone.down.fill") }
            }.labelStyle(.iconOnly).buttonStyle(.borderedProminent).controlSize(.large)
            if let text = session.handoffToConversation(), let onHandoff {
                Button("交回当前对话") { onHandoff(text); session.stop() }.buttonStyle(.bordered)
            }
        }.padding().presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        .task { if session.state == .idle { await session.startFromUI() } }
        .onDisappear { if session.state == .connecting || session.state == .active || session.state == .paused { session.stop() } }
    }
    private var title: String { switch session.state { case .idle: return "实时语音"; case .connecting: return "正在连接…"; case .active: return "实时通话"; case .paused: return "通话已暂停"; case .ended: return "通话已结束"; case .failed: return "通话未能继续" } }
}
