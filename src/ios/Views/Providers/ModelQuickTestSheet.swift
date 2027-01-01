import SwiftUI
import AVFoundation

private let qtLog = AppLogger(category: "QuickTest")

/// [T-ios-model-quick-test] Runs one modality-matched smoke test at a time, outside any chat.
struct ModelQuickTestSheet: View {
    let entry: ModelEntry
    @Environment(\.presentationMode) private var presentationMode

    enum Kind: String, CaseIterable {
        case text, imageGen, speechOut, transcription
        var title: LocalizedStringKey {
            switch self {
            case .text: return "Text"
            case .imageGen: return "Image generation"
            case .speechOut: return "Speech output"
            case .transcription: return "Transcription"
            }
        }
        var icon: String {
            switch self {
            case .text: return "text.bubble"
            case .imageGen: return "photo.badge.plus"
            case .speechOut: return "speaker.wave.2"
            case .transcription: return "waveform.badge.mic"
            }
        }
    }

    @StateObject private var model: TestSession
    @State private var audioPlayer: AVAudioPlayer?

    init(entry: ModelEntry) {
        self.entry = entry
        _model = StateObject(wrappedValue: TestSession(entry: entry))
    }

    var body: some View {
        CompatNavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    ForEach(model.runs) { run in
                        TestCard(run: run, onPlay: playAudio, isSessionRunning: model.isRunning) {
                            model.run(run.kind)
                        }
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle(LKey("Quick Test"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarLeading) {
                    Button(AppLocalized("Done")) { presentationMode.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .compatTopBarTrailing) {
                    if model.isRunning {
                        Button(model.isCancelling ? R20UIStrings.text("正在取消…", "Cancelling…")
                            : R20UIStrings.text("取消测试", "Cancel test")) { model.cancel() }
                            .disabled(model.isCancelling)
                    }
                }
            }
        }
        .onAppear { model.runInitialIfNeeded() }
        .onDisappear {
            model.cancel()
            audioPlayer?.stop()
            audioPlayer = nil
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: CompatSymbol.resolve("bolt.badge.checkmark"))
                .font(.title3)
                .foregroundColor(.accentColor)
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.model.displayName).font(.headline)
                Text(entry.model.id).font(.caption2).foregroundColor(.secondary)
            }
            Spacer()
        }
    }

    private func playAudio(_ data: Data) {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            let player = try AVAudioPlayer(data: data)
            player.volume = 1.0
            player.prepareToPlay()
            player.play()
            audioPlayer = player  // Retain through playback.
        } catch {
            qtLog.error("[QuickTest] audio playback failed")
        }
    }
}

// MARK: - One test's lifecycle

@MainActor
final class TestRun: ObservableObject, Identifiable {
    enum State: Equatable {
        case idle, running, cancelled
        case text(String)
        case image(Data)
        case audio(Data)
        case transcript(spoken: String, heard: String)
        case failure(String)
    }

    let id: String
    let kind: ModelQuickTestSheet.Kind
    @Published var state: State = .idle
    @Published var metrics: QuickTestMetrics?

    init(kind: ModelQuickTestSheet.Kind) {
        self.kind = kind
        self.id = kind.rawValue
    }
}

struct QuickTestMetrics: Equatable {
    var total: TimeInterval
    var firstText: TimeInterval? = nil
    var charactersPerSecond: Double? = nil
}

/// Times visible delivery, not server-side generation or billing tokens.
struct QuickTestTextSample {
    private(set) var text = ""
    static let subscriptionOutputBudget = 512
    private var parser = OpenAIAgentProvider.ThinkPrefixStreamParser()
    private var latestDeltaTime: TimeInterval?
    private var first: TimeInterval?
    private var last: TimeInterval?
    private var firstCharacterCount = 0

    mutating func receive(_ event: LLMStreamChunk, at elapsed: TimeInterval) {
        guard case .text(let delta) = event, !delta.isEmpty else { return }
        latestDeltaTime = elapsed
        // Some Chat Completions relays embed reasoning in an initial <think> block.
        let visible = parser.consume(delta).visible
        appendVisible(visible, at: elapsed)
    }

    mutating func finish() {
        let tail = parser.finishTurn().visible
        if let latestDeltaTime, !tail.isEmpty { appendVisible(tail, at: latestDeltaTime) }
    }

    private mutating func appendVisible(_ delta: String, at elapsed: TimeInterval) {
        text += delta
        guard !delta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if first == nil {
            first = elapsed
            firstCharacterCount = text.trimmingCharacters(in: .whitespacesAndNewlines).count
        }
        last = elapsed
    }

    func metrics(total: TimeInterval) -> QuickTestMetrics {
        var result = QuickTestMetrics(total: total, firstText: first)
        guard let first, let last else { return result }
        let window = last - first
        let count = text.trimmingCharacters(in: .whitespacesAndNewlines).count
            - firstCharacterCount
        // Ignore effectively buffered delivery and avoid splitting grapheme clusters per delta.
        if window >= 0.1, count > 0 { result.charactersPerSecond = Double(count) / window }
        return result
    }
}

@MainActor
final class TestSession: ObservableObject {
    let entry: ModelEntry
    let runs: [TestRun]
    @Published private(set) var isRunning = false
    @Published private(set) var isCancelling = false
    private var started = false
    private var activeTask: Task<Void, Never>?
    private let operation: @MainActor (ModelQuickTestSheet.Kind, ModelEntry) async throws -> (TestRun.State, QuickTestMetrics)

    init(entry: ModelEntry,
         operation: (@MainActor (ModelQuickTestSheet.Kind, ModelEntry) async throws -> (TestRun.State, QuickTestMetrics))? = nil) {
        self.entry = entry
        self.operation = operation ?? Self.measure
        let modalities = entry.model.modalityOverride ?? entry.model.capabilities.supportedModalities
        self.runs = Self.applicableKinds(for: modalities).map { TestRun(kind: $0) }
    }

    deinit { activeTask?.cancel() }

    static func applicableKinds(for modalities: ModelModality) -> [ModelQuickTestSheet.Kind] {
        var kinds: [ModelQuickTestSheet.Kind] = []
        if modalities.contains(.textOutput) { kinds.append(.text) }
        if modalities.contains(.imageOutput) { kinds.append(.imageGen) }
        if modalities.contains(.audioOutput) { kinds.append(.speechOut) }
        if modalities.contains(.audioInput) { kinds.append(.transcription) }
        return kinds.isEmpty ? [.text] : kinds
    }

    @discardableResult
    func runInitialIfNeeded() -> Task<Void, Never>? {
        guard !started else { return nil }
        started = true
        return run(.text)
    }

    @discardableResult
    func run(_ kind: ModelQuickTestSheet.Kind) -> Task<Void, Never>? {
        guard activeTask == nil, let run = runs.first(where: { $0.kind == kind }) else { return nil }
        let operation = self.operation
        let entry = self.entry
        let task = Task { [weak self] in
            let start = ProcessInfo.processInfo.systemUptime
            defer {
                self?.activeTask = nil
                self?.isRunning = false
                self?.isCancelling = false
            }
            do {
                try Task.checkCancellation()
                let (state, metrics) = try await operation(kind, entry)
                try Task.checkCancellation()
                run.metrics = metrics
                run.state = state
            } catch {
                if Task.isCancelled || error is CancellationError {
                    run.state = .cancelled
                } else {
                    run.metrics = QuickTestMetrics(total: ProcessInfo.processInfo.systemUptime - start)
                    run.state = .failure(Self.safeFailure(error))
                }
            }
        }
        activeTask = task
        isRunning = true
        run.metrics = nil
        run.state = .running
        return task
    }

    func cancel() {
        guard let activeTask, !isCancelling else { return }
        isCancelling = true
        activeTask.cancel()
    }

    private static func safeFailure(_ error: Error) -> String {
        // Provider errors may contain raw response bodies, URLs or credentials.
        if let failure = error as? R25Buddy.Failure { return R25Buddy.userMessage(failure) }
        return (error as? QuickTestError)?.errorDescription
            ?? R20UIStrings.text("测试未完成。请检查服务商与模型设置。",
                                 "Test failed. Check the provider and model settings.")
    }

    private static func measure(_ kind: ModelQuickTestSheet.Kind, entry: ModelEntry) async throws -> (TestRun.State, QuickTestMetrics) {
        let start = ProcessInfo.processInfo.systemUptime
        if kind == .text {
            let provider = try await quickTestProvider(for: entry)
            try Task.checkCancellation()
            let messages = [LLMMessage(role: .user,
                content: "Hi! I'm setting you up in Minis. Say hello in two short, friendly sentences.")]
            let sample = try await measureText(provider, messages: messages, startedAt: start)
            let text = sample.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                throw QuickTestError.noOutput(R20UIStrings.text("未收到文本。", "No text was returned."))
            }
            return (.text(text), sample.metrics(total: ProcessInfo.processInfo.systemUptime - start))
        }
        let state = try await performMediaTest(kind, entry: entry)
        return (state, QuickTestMetrics(total: ProcessInfo.processInfo.systemUptime - start))
    }

    private static func measureText(_ provider: any LLMProvider, messages: [LLMMessage],
                                    startedAt: TimeInterval) async throws -> QuickTestTextSample {
        var sample = QuickTestTextSample()
        // Gemini-derived simple streams flatten thought parts into `.text`. Use their
        // typed streams instead, without declaring tools or enabling extra thinking.
        let contents: [[String: Any]] = messages.map { ["role": $0.role == .user ? "user" : "model",
                                                        "parts": [["text": $0.content]]] }
        let typedStream: AsyncThrowingStream<GeminiStreamEvent, Error>?
        switch provider {
        case let gemini as GeminiProvider:
            typedStream = try await gemini.streamWithTools(contents: contents, systemPrompt: nil,
                                                          maxTokens: 128, tools: [])
        case let antigravity as AntigravityProvider:
            typedStream = try await antigravity.streamWithTools(contents: contents, systemPrompt: nil,
                                                               maxTokens: 128, tools: [])
        default:
            typedStream = nil
        }
        if let typedStream {
            for try await event in typedStream {
                try Task.checkCancellation()
                if case .textDelta(let delta) = event {
                    sample.receive(.text(delta), at: ProcessInfo.processInfo.systemUptime - startedAt)
                }
            }
            try Task.checkCancellation()
            sample.finish()
            return sample
        }
        let budget = (provider as? OpenAIProvider)?.isWorkBuddy == true
            ? QuickTestTextSample.subscriptionOutputBudget : 128
        let stream = try await provider.streamMessage(messages: messages, systemPrompt: nil,
                                                      maxTokens: budget, temperature: nil)
        for try await event in stream {
            try Task.checkCancellation()
            sample.receive(event, at: ProcessInfo.processInfo.systemUptime - startedAt)
        }
        try Task.checkCancellation()
        sample.finish()
        return sample
    }

    // MARK: - Per-kind test

    /// Exposed as `performTestStatic` for the debug server Quick Test endpoint.
    static func performTestStatic(_ kind: ModelQuickTestSheet.Kind, entry: ModelEntry) async throws -> TestRun.State {
        do {
            let (state, _) = try await measure(kind, entry: entry)
            return state
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw QuickTestError.failed(safeFailure(error))
        }
    }
    /// [T-quicktest-opencode-session] A Quick Test belongs to no chat, so it
    /// used to build its provider with no session id. OpenCode Go routes by
    /// `x-opencode-session` and rejects a request without one
    /// ("400 Request is missing x-opencode-session and cannot be routed"), so
    /// every Quick Test of an OpenCode Go model failed. A Quick Test is a
    /// one-off conversation of its own: it gets a fresh id per run. Only an
    /// instance on the OpenCode channel turns the id into a header
    /// (LLMProviderFactory gates on `isOpenCodeChannel`); nothing changes for
    /// any other provider.
    static func quickTestSessionId() -> String { UUID().uuidString }

    static func quickTestProvider(for entry: ModelEntry) async throws -> any LLMProvider {
        try await LLMProviderFactory.makeProvider(for: entry, sessionId: quickTestSessionId())
    }

    private static func performMediaTest(_ kind: ModelQuickTestSheet.Kind, entry: ModelEntry) async throws -> TestRun.State {
        switch kind {
        case .text:
            throw QuickTestError.unsupported(R20UIStrings.text("文本测试需要流式接口。", "Text tests require streaming."))
        case .imageGen:
            let provider = try await quickTestProvider(for: entry)
            guard let openAI = provider as? OpenAIProvider else {
                throw QuickTestError.unsupported(AppLocalized("This model's provider doesn't support image generation via Quick Test."))
            }
            try Task.checkCancellation()
            let resp = try await openAI.generateImage(
                prompt: "A friendly cute mascot logo for an app called Minis, minimalist, centered, soft colors",
                n: 1, size: "1024x1024", quality: nil)
            guard let img = resp.mediaAttachments.first(where: { $0.type == .image }) else {
                throw QuickTestError.noOutput(AppLocalized("No image was returned."))
            }
            return .image(img.data)

        case .speechOut:
            // Built-in System voices have no real ProviderInstance — route them to
            // the offline SystemVoiceProvider directly, passing the selected voice
            // identifier so the test speaks in THAT voice (not the language default).
            if VoiceProviderResolver.isSystemEntry(entry.providerInstanceId) {
                let voiceId = VoiceProviderResolver.selectedSystemVoiceId(entry.id) ?? entry.model.id
                // Speak native sample text matching the voice's language (a zh voice
                // reading English sounds wrong).
                let lang = AVSpeechSynthesisVoice(identifier: voiceId)?.language
                let sample = SystemVoiceProvider.sampleText(forLanguage: lang)
                let req = VoiceOutputRequest(
                    input: sample,
                    model: voiceId, voice: voiceId, speed: nil, responseFormat: .wav)
                let data = try await SystemVoiceProvider.shared.synthesize(req)
                guard !data.isEmpty else { throw QuickTestError.noOutput(AppLocalized("No audio was returned.")) }
                return .audio(data)
            }
            guard let instance = ProviderConfigStore.shared.instance(for: entry.providerInstanceId),
                  let voice = VoiceProviderFactory.make(for: instance), voice.supportsVoiceOutput else {
                throw QuickTestError.unsupported(AppLocalized("This model can't be used for speech output."))
            }
            let req = VoiceOutputRequest(
                input: "Hi! This is Minis testing text to speech.",
                model: entry.model.id, voice: entry.model.id, speed: nil, responseFormat: .mp3,
                resolvedModel: entry.model)
            let data = try await voice.synthesize(req)
            guard !data.isEmpty else { throw QuickTestError.noOutput(AppLocalized("No audio was returned.")) }
            return .audio(data)

        case .transcription:
            guard let instance = ProviderConfigStore.shared.instance(for: entry.providerInstanceId),
                  let voice = VoiceProviderFactory.make(for: instance), voice.supportsVoiceInput else {
                throw QuickTestError.unsupported(AppLocalized("This model can't be used for transcription."))
            }
            let spoken = "Hello from Minis, testing speech to text."
            let wav = try await synthesizeTestWAV(spoken)
            try Task.checkCancellation()
            // `resolvedModel` is what `VoiceProvider.transcribe` gates
            // chat-based ASR on (`if let model = request.resolvedModel`).
            // Omitting it made that branch unreachable from Quick Test, so
            // every audio-capable CHAT model was sent to the Whisper-style
            // REST endpoint regardless of provider — on OpenRouter that is the
            // "Model … does not exist" 400.
            let req = VoiceInputRequest(audioData: wav, model: entry.model.id, language: "en",
                                        responseFormat: .json, prompt: nil,
                                        resolvedModel: entry.model)
            let resp = try await voice.transcribe(req)
            let heard = resp.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return .transcript(spoken: spoken, heard: heard.isEmpty ? AppLocalized("(empty transcription)") : heard)
        }
    }

    // MARK: - On-device test-clip synthesis (for transcription test)

    /// Synthesize `text` to 16 kHz mono PCM WAV via AVSpeechSynthesizer's
    /// buffer-callback API (iOS 16+). Self-contained — no bundled audio asset.
    private static func synthesizeTestWAV(_ text: String) async throws -> Data {
        try Task.checkCancellation()
        // Hold the synthesizer through the buffer sentinel, or stop it on cancellation.
        let synth = AVSpeechSynthesizer()
        defer { if Task.isCancelled { synth.stopSpeaking(at: .immediate) } }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        let stream = AsyncStream<AVAudioPCMBuffer> { continuation in
            synth.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 { continuation.finish() }
                else { continuation.yield(pcm) }
            }
        }
        var pcmChunks: [AVAudioPCMBuffer] = []
        for await pcm in stream {
            try Task.checkCancellation()
            pcmChunks.append(pcm)
        }
        try Task.checkCancellation()
        return try makeWAV(from: pcmChunks)
    }

    private static func makeWAV(from buffers: [AVAudioPCMBuffer]) throws -> Data {
        guard let first = buffers.first else {
            throw QuickTestError.noOutput("No audio was synthesized for the test clip.")
        }
        let srcFormat = first.format
        guard let dstFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true) else {
            throw QuickTestError.noOutput("Couldn't build target audio format.")
        }
        guard let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
            throw QuickTestError.noOutput("Couldn't build audio converter.")
        }
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("minis-quicktest-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        do {
            let outFile = try AVAudioFile(forWriting: tmpURL,
                                          settings: dstFormat.settings,
                                          commonFormat: .pcmFormatInt16, interleaved: true)
            for buf in buffers {
                try Task.checkCancellation()
                let ratio = dstFormat.sampleRate / srcFormat.sampleRate
                let capacity = AVAudioFrameCount(Double(buf.frameLength) * ratio) + 1024
                guard let outBuf = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: capacity) else { continue }
                var fed = false
                var convError: NSError?
                converter.convert(to: outBuf, error: &convError) { _, status in
                    if fed { status.pointee = .noDataNow; return nil }
                    fed = true
                    status.pointee = .haveData
                    return buf
                }
                if let convError { throw convError }
                if outBuf.frameLength > 0 { try outFile.write(from: outBuf) }
            }
        }
        return try Data(contentsOf: tmpURL)
    }

    enum QuickTestError: LocalizedError {
        case unsupported(String)
        case noOutput(String)
        case failed(String)
        var errorDescription: String? {
            switch self {
            case .unsupported(let s), .noOutput(let s), .failed(let s): return s
            }
        }
    }
}

// MARK: - One result card

private struct TestCard: View {
    @ObservedObject var run: TestRun
    let onPlay: (Data) -> Void
    let isSessionRunning: Bool
    let onRun: () -> Void
    /// Guards one-shot auto-play so a re-render doesn't replay the clip.
    @State private var autoPlayed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: CompatSymbol.resolve(run.kind.icon)).foregroundColor(.accentColor)
                Text(run.kind.title).font(.subheadline.weight(.semibold))
                Spacer()
                statusBadge
            }
            content
            if run.state != .running {
                Button(run.state == .idle ? R20UIStrings.text("开始测试", "Run test")
                    : R20UIStrings.text("重新测试", "Run again"), action: onRun)
                    .buttonStyle(.borderless)
                    .disabled(isSessionRunning)
            }
            if let metrics = run.metrics {
                Text(metricSummary(metrics)).font(.caption.monospacedDigit()).foregroundColor(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        // Auto-play the speech result the moment it arrives, so a voice Quick Test
        // speaks on its own (no manual Play tap) — matching the "tap Quick Test →
        // hear the voice" expectation. The Play button remains for replays. A
        // fresh "Run again" resets the run to .running, re-arming the one-shot.
        .onChange(of: run.state) { newState in
            if case .audio(let data) = newState, !autoPlayed {
                autoPlayed = true
                onPlay(data)
            }
            if case .running = newState { autoPlayed = false }
        }
        .onAppear {
            if case .audio(let data) = run.state, !autoPlayed {
                autoPlayed = true
                onPlay(data)
            }
        }
    }

    @ViewBuilder private var statusBadge: some View {
        switch run.state {
        case .running:
            ProgressView()
        case .failure:
            Image(systemName: CompatSymbol.resolve("xmark.octagon.fill")).foregroundColor(.red)
        case .idle, .cancelled:
            EmptyView()
        default:
            Image(systemName: CompatSymbol.resolve("checkmark.seal.fill")).foregroundColor(.green)
        }
    }

    private func metricSummary(_ metrics: QuickTestMetrics) -> String {
        let total = String(format: "%.2f", metrics.total)
        var parts = [R20UIStrings.text("总耗时 \(total) 秒", "Total \(total) s")]
        if let first = metrics.firstText {
            let value = String(format: "%.2f", first)
            parts.append(R20UIStrings.text("首字 \(value) 秒", "First text \(value) s"))
        }
        if let rate = metrics.charactersPerSecond {
            let value = String(format: "%.1f", rate)
            parts.append(R20UIStrings.text("\(value) 字符/秒", "\(value) chars/s"))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var content: some View {
        switch run.state {
        case .idle:
            EmptyView()
        case .cancelled:
            Text(R20UIStrings.text("已取消", "Cancelled")).font(.caption).foregroundColor(.secondary)
        case .running:
            Text(R20UIStrings.text("测试中…", "Testing…")).font(.caption).foregroundColor(.secondary)

        case .text(let reply):
            Text(reply).font(.subheadline).compatTextSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

        case .image(let data):
            // [R19.6 P6] No synchronous `UIImage(data:)` in `body`: the preview
            // decodes asynchronously through the shared byte-backed cache.
            QuickTestImagePreview(data: data)

        case .audio(let data):
            Button {
                onPlay(data)
            } label: {
                Label(LKey("Play"), systemImage: CompatSymbol.resolve("play.circle.fill")).font(.title3)
            }
            .buttonStyle(.borderless)

        case .transcript(let spoken, let heard):
            labeled("Spoken (test clip)", spoken)
            labeled("Transcribed", heard)

        case .failure(let message):
            Text(message).font(.caption).foregroundColor(.secondary).compatTextSelection(.enabled)
        }
    }

    private func labeled(_ title: LocalizedStringKey, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2.weight(.medium)).foregroundColor(.secondary)
            Text(text).font(.subheadline).compatTextSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// [R19.6 P6] Async preview for a Quick Test image result (generated image
/// bytes, possibly decoded from provider base64). Uses the shared byte-backed
/// decode cache: content-fingerprint keyed, ImageIO-downsampled to the 220 pt
/// preview size, coalesced and charged to the `.fileDecode` lease off-main.
/// A failed decode falls back to the byte-count text instead of a blank frame.
private struct QuickTestImagePreview: View {
    let data: Data
    @State private var image: UIImage?
    @State private var failed = false

    private var fingerprint: String { "quicktest-\(mediaContentFingerprint(data))" }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else if failed {
                Text("Received \(data.count) bytes (couldn't decode preview)")
                    .font(.caption).foregroundColor(.secondary)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 120)
            }
        }
        .compatTask(id: fingerprint) {
            await loadPreviewIfNeeded()
        }
    }

    @MainActor
    private func loadPreviewIfNeeded() async {
        let maxPixel: CGFloat = 660 // 220 pt preview at up to 3x
        if let cached = cachedSharedDecodedImage(data: data, fingerprint: fingerprint, maxPixelSize: maxPixel) {
            image = cached
            failed = false
            return
        }
        let decoded = await loadSharedDecodedImage(data: data, fingerprint: fingerprint, maxPixelSize: maxPixel)
        guard !Task.isCancelled else { return }
        if let decoded {
            image = decoded
            failed = false
        } else {
            failed = true
        }
    }
}
