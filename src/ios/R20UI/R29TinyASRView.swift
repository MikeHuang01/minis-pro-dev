import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct R29TinyASRView: View {
    @AppStorage(R29TinyASR.useForSpeechKey) private var useForSpeech = false
    @AppStorage(R29TinyASR.packKey) private var packID = R29TinyASR.defaultPackID
    @AppStorage(R29TinyASR.languageKey) private var language = R29TinyASR.defaultLanguage
    @State private var installed: Set<String> = []
    @State private var work: Work?
    @State private var operation: Task<Void, Never>?
    @State private var isPickingAudio = false
    @State private var pendingRemoval: R29TinyASR.Pack?
    @State private var showRemoval = false
    @State private var error: ErrorMessage?
    @State private var transcript = ""

    private enum Work: Equatable {
        case download(String), remove, transcribe
    }

    private struct ErrorMessage: Identifiable {
        let id = UUID()
        let text: String
    }

    private var selectedPack: R29TinyASR.Pack? {
        R29TinyASR.packs.first { $0.id == packID }
    }

    private var canRecognize: Bool {
        R29TinyASR.isAvailable && installed.contains(packID) && selectedPack?.languages.contains(language) == true
    }

    var body: some View {
        List {
            settings
            modelList
            localFileSection
            Section {
                Text("TinyASR · Apache 2.0  •  Silero VAD · MIT")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle(t("离线语音识别", "Offline Speech Recognition"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            do { try await refresh() } catch { show(error) }
        }
        .onDisappear {
            operation?.cancel()
            transcript = ""
        }
        .fileImporter(isPresented: $isPickingAudio, allowedContentTypes: [.audio]) { result in
            switch result {
            case .failure(let failure): show(failure)
            case .success(let url):
                transcript = ""
                perform(.transcribe) {
                    let text = try await R29TinyASR.shared.transcribe(fileURL: url)
                    try Task.checkCancellation()
                    transcript = text
                }
            }
        }
        .confirmationDialog(t("删除此语言包？", "Delete this language pack?"), isPresented: $showRemoval,
                            titleVisibility: .visible, presenting: pendingRemoval) { pack in
            Button(t("删除语言包", "Delete Language Pack"), role: .destructive) {
                perform(.remove) { try await R29TinyASR.shared.remove(pack) }
            }
            Button(t("取消", "Cancel"), role: .cancel) {}
        } message: { _ in
            Text(t("删除后需要重新下载才能识别该语言。", "You’ll need to download the pack again to recognize its languages."))
        }
        .alert(item: $error) { error in
            Alert(title: Text(t("离线语音识别", "Offline Speech Recognition")),
                  message: Text(error.text),
                  dismissButton: .default(Text(t("好", "OK"))))
        }
    }

    private var settings: some View {
        Section {
            Toggle(t("聊天语音仅离线识别", "Require offline recognition for chat voice"), isOn: $useForSpeech)
            if !R29TinyASR.isAvailable {
                Label(t("此构建未包含 TinyASR 离线引擎。", "This build does not include the TinyASR engine."),
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            }
            if let pack = selectedPack {
                LabeledContent(t("所选语言包", "Selected pack"), value: packName(pack))
                Picker(t("识别语言", "Recognition language"), selection: $language) {
                    ForEach(pack.languages, id: \.self) { code in
                        Text(languageName(code)).tag(code)
                    }
                }
                .disabled(work != nil)
                if !installed.contains(pack.id), R29TinyASR.isAvailable {
                    Text(t("请先下载所选语言包，或选择一个已下载的语言包。",
                           "Download the selected pack first, or choose an installed pack."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        } footer: {
            Text(t("启用后，聊天语音不会回退到在线识别。只有下载模型需要联网。",
                   "When enabled, chat voice does not fall back to online recognition. Only model downloads require a connection."))
        }
    }

    private var modelList: some View {
        Section {
            ForEach(R29TinyASR.packs) { pack in
                modelRow(pack)
            }
        } header: {
            Text(t("离线语言包", "Offline Language Packs"))
        } footer: {
            let size = byteSize(R29TinyASR.sharedDownloadBytes)
            Text(t("首次下载另含约 \(size) 的共用模型。删除最后一个语言包时也会删除共用模型。",
                   "The first download includes about \(size) of shared models. Removing the last pack also removes the shared models."))
        }
    }

    private func modelRow(_ pack: R29TinyASR.Pack) -> some View {
        let isInstalled = installed.contains(pack.id)
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(packName(pack))
                Text(isInstalled ? t("已下载", "Installed") : byteSize(pack.downloadBytes))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 12) {
                if work == .download(pack.id) {
                    ProgressView()
                        .accessibilityLabel(t("正在下载并校验模型", "Downloading and verifying models"))
                    Button(t("取消", "Cancel")) { operation?.cancel() }
                } else if isInstalled {
                    if pack.id == packID {
                        Text(t("已选用", "Selected"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Button(t("选用", "Use")) {
                            packID = pack.id
                            if !pack.languages.contains(language), let first = pack.languages.first { language = first }
                        }
                        .disabled(work != nil || !R29TinyASR.isAvailable)
                    }
                    Button(role: .destructive) {
                        pendingRemoval = pack
                        showRemoval = true
                    } label: {
                        Image(systemName: "trash").accessibilityLabel(t("删除语言包", "Delete language pack"))
                    }
                    .disabled(work != nil)
                } else {
                    Button(t("下载", "Download")) {
                        perform(.download(pack.id)) { try await R29TinyASR.shared.install(pack) }
                    }
                    .disabled(work != nil || !R29TinyASR.isAvailable)
                }
            }
            .buttonStyle(.borderless)
        }
    }

    private var localFileSection: some View {
        Section {
            Button { isPickingAudio = true } label: {
                Label(t("选择本地音频…", "Choose Local Audio…"), systemImage: "waveform")
            }
            .disabled(!canRecognize || work != nil)
            if work == .transcribe {
                ProgressView(t("正在本机转写…", "Transcribing on this device…"))
            }
            if !transcript.isEmpty {
                Text(transcript).textSelection(.enabled)
                Button(t("清除转写", "Clear Transcript")) { transcript = "" }
            }
        } header: {
            Text(t("本地音频转写", "Local Audio Transcription"))
        } footer: {
            Text(t("音频不会上传，此处的转写结果不会写入聊天或历史。",
                   "Audio is not uploaded. Transcripts here are not saved to chats or history."))
        }
    }

    private func perform(_ action: Work, run: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        work = action
        operation = Task { @MainActor in
            defer { work = nil; operation = nil }
            do {
                try Task.checkCancellation()
                try await run()
                try await refresh()
            } catch is CancellationError {
                // Keep already-installed packs visible after cancellation.
                try? await refresh()
            } catch {
                try? await refresh()
                show(error)
            }
        }
    }

    private func refresh() async throws {
        installed = try await R29TinyASR.shared.installedPackIDs()
    }

    private func show(_ failure: Error) {
        guard !Task.isCancelled else { return }
        error = ErrorMessage(text: failure.localizedDescription)
    }

    private func packName(_ pack: R29TinyASR.Pack) -> String {
        switch pack.id {
        case "ar": return t("阿拉伯语（标准语及方言）", "Arabic (standard and dialects)")
        case "ja": return t("日语（标准、平假名、片假名）", "Japanese (standard, hiragana, katakana)")
        case "uz": return t("乌兹别克语（拉丁文和西里尔文）", "Uzbek (Latin and Cyrillic)")
        default:
            let names = pack.languages.map(languageName)
            return Array(Set(names)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                .joined(separator: t("、", ", "))
        }
    }

    private func languageName(_ code: String) -> String {
        switch code {
        case "zh-Hans": return t("简体中文", "Chinese (Simplified)")
        case "zh-Hant": return t("繁体中文", "Chinese (Traditional)")
        case "yue": return t("粤语", "Cantonese")
        case "sr_latn": return t("塞尔维亚语（拉丁文）", "Serbian (Latin)")
        default:
            let locale = Locale(identifier: t("zh-Hans", "en"))
            return locale.localizedString(forIdentifier: code) ?? code
        }
    }

    private func byteSize(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func t(_ zh: String, _ en: String) -> String { R20UIStrings.text(zh, en) }
}
