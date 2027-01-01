import Foundation
import CryptoKit
import zlib
#if canImport(TinyASR) && !targetEnvironment(macCatalyst)
import TinyASR
#endif

/// The Bot 1.17(33) catalog, pinned to the same public model revision.
actor R29TinyASR {
    struct Pack: Identifiable, Sendable {
        let id: String
        let languages: [String]
        fileprivate let asset: Asset

        fileprivate init(_ id: String, _ languages: String, _ bytes: Int, _ gitBlob: String) {
            self.id = id
            self.languages = languages.split(separator: ",").map(String.init)
            self.asset = Asset(name: id + ".tzf", bytes: bytes, gitBlob: gitBlob)
        }

        var downloadBytes: Int { asset.bytes }
    }

    fileprivate struct Asset: Sendable {
        let name: String
        let bytes: Int
        let gitBlob: String
    }

    enum Failure: LocalizedError {
        case engineUnavailable, modelMissing, unsupportedLanguage, busy, invalidAudio, invalidWAV, badDownload, badModel, noSpeech

        var errorDescription: String? {
            switch self {
            case .engineUnavailable: return "此构建未包含 TinyASR 离线引擎。"
            case .modelMissing: return "请先在离线语音识别中下载所选语言包。"
            case .unsupportedLanguage: return "所选语言不受此模型支持。"
            case .busy: return "正在安装语言包，请等待下载完成或取消。"
            case .invalidAudio: return "只能识别设备上的可读音频文件。"
            case .invalidWAV: return "WAV 格式必须为标准 44 字节 PCM 头、16 kHz 单声道 16 位音频。"
            case .badDownload: return "模型下载失败或校验不通过，请重试。"
            case .badModel: return "无法打开离线模型，请删除并重新下载语言包。"
            case .noSpeech: return "未识别到语音。"
            }
        }
    }

    static let shared = R29TinyASR()
    static let useForSpeechKey = "r29.tinyASR.useForSpeech"
    static let packKey = "r29.tinyASR.pack"
    static let languageKey = "r29.tinyASR.language"
    static let defaultPackID = "zh"
    static let defaultLanguage = "zh-Hans"
    static var isAvailable: Bool {
        #if canImport(TinyASR) && !targetEnvironment(macCatalyst)
        return true
        #else
        return false
        #endif
    }

    // Public Apache-2.0 TinyASR weights; shared MIT Silero VAD. The Git blob IDs
    // cover the complete compressed files from the exact Bot GitHub mirror.
    private static let gitRevision = "388ffb2eb7d3ba39d9c6b39272f2d6a47b1dc454"
    private static let hfRevision = "0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239"
    private static let vad = Asset(name: "silero_vad.onnx", bytes: 1936861, gitBlob: "a7c248644718ed29544de783889463a292995045")
    private static let paragraph = Asset(name: "tinypar.tpar", bytes: 714848, gitBlob: "32979b5bb15f2d83da7d5de3a78cd2c402d41011")
    static let sharedDownloadBytes = 1936861 + 714848
    static let packs: [Pack] = [
        Pack("en-ru-uk", "en,ru,uk", 33400935, "b3c9fc7d8f0270eaeae847dfb85d43e81450308f"),
        Pack("en-es-it-pt", "es,it,pt", 32201841, "fa7fd4dd5521159511303a93b307cef17dfbd7b7"),
        Pack("uz", "uz-Latn,uz-Latin-Russian,uz-Cyrl", 34192850, "c401f86636f691edb358866ac1deafed68cc812f"),
        Pack("fa", "fa", 35815700, "548616f1c77cf1bc24e23b851b1d4f83310f2871"),
        Pack("en-km", "km", 30127841, "d27d2c9df9ecf6fdb60a7a4f5a08e22a402c2264"),
        Pack("en-fa", "en,fa", 30111631, "7e05ada18689b74815f301c02157c898bbd855a5"),
        Pack("ar", "ar,ar-EG,ar-Levantine,ar-Gulf,ar-IQ,ar-MA,ar-DZ,ar-TN,ar-LY,ar-SD,ar-YE,ar-MR", 31288207, "e5b5af55e1ffcb6a8810ac80c3f84070c519e02d"),
        Pack("id-ms", "id,ms", 31307751, "e62b09365ba24bfeb475a8704dd6c37104669bf6"),
        Pack("fr-de", "fr,de", 32274593, "12ade73014b8d33d2b7b12fa23b8e8fd5e9180e0"),
        Pack("zh", "zh-Hans,zh-Hant", 37248441, "ba43ae0609a817720c61a403bf7f7dd3039740b4"),
        Pack("tr-az", "tr,az", 31313514, "1aaa2c366bd33dc6d269f126d5704a2b4aecc2c7"),
        Pack("hi-mr-ur", "hi,hi-Deva,mr,mr-Deva,ur", 31845599, "27176a4e7ca0cb5f1b4fe709a5c60c257c372aeb"),
        Pack("pl-cs-sk", "pl,cs,sk", 31813790, "793fdfaa21522e330f0e2d62b8bd8154be4d40df"),
        Pack("bg-sr-hr-bs-sl-mk", "bg,sr,sr_latn,hr,bs,sl,mk", 36792926, "b9ac452fb4267758da0232cb4420d6fa2fa7e804"),
        Pack("ko", "ko", 37771646, "f9bdfb76ffc02fc10a2ae16b1b759f62f5679b08"),
        Pack("vi", "vi", 36794081, "eeb9ddeb0ea627bf6e808eb1381d3c5a2d6fd790"),
        Pack("nl-sv-no-da-is-af", "nl,sv,no-Bokmål,no-Nynorsk,da,is,af", 38278216, "3899856af968762647f00c6d296a93497e87b93b"),
        Pack("ja", "ja,ja-Hira,ja-Kana", 38764152, "72c82e4d2acc91d8a00adabec8f50d2e7c1266e4"),
        Pack("he", "he", 37799563, "31950e1a4d12af7f8964f91aefaf7d0b8449eb45"),
        Pack("kk-ky", "kk,ky", 37766871, "2c7ee4f5d434a94861f4b47bc2fa406a59605ee1"),
        Pack("th-lo", "th,lo", 36804890, "63c26a1290c918b402e7cb198f3a9e934bc73ff5"),
        Pack("my", "my", 35838550, "43675ed1906ef782fd3e6638925d9512b7a50d9a"),
        Pack("gu-bn-pa-si-or-as", "gu,bn,pa,si,or,as", 38290793, "55dd275c1bdfaf5ed1d01f5681bac8d145a0c1f2"),
        Pack("ta-te-kn-ml", "ta,te,kn,ml", 38749394, "023013fca051f4992c716fc187a42eb3ffd15deb"),
        Pack("hu-fi-et", "hu,fi,et", 37774766, "06470ed242f8447ce4fbd9ff5474ab6a1bc18161"),
        Pack("ro-sq", "ro,sq", 36809390, "46092b338d97dc2892daa5025f33ea5ce5cccf6c"),
        Pack("el", "el", 35845004, "5818dac493899ecc51719473660717419e3ff072"),
        Pack("ka-hy", "ka,hy", 36813389, "912d07579523bce90740b97f6c34507873ecd3dd"),
        Pack("yue", "yue", 39728127, "072482a3ba57013df0d1028769ff7af8dfa1e42d"),
        Pack("lt-lv", "lt,lv", 36807639, "86b59bf69fd4cba0d93dbf651f8c6f20320f57d8"),
        Pack("ku", "ku-Kurmanji,ku-Sorani", 36787172, "de6b8d4792a4e1aaaba0ccf8cc228ff0fa72f65a"),
        Pack("tt-ba", "tt,ba", 37754690, "a1416247f9cfb009222f5ae4fe6ee2463b132fdb"),
        Pack("mn", "mn", 36715471, "a41a44c3da359041fa0ba9e0a9220cd4bd11a799"),
        Pack("tg", "tg", 36742404, "4890e8659d226ac50c34392eb592f522c1387aa7"),
        Pack("tk", "tk", 36778359, "4747052681da3087fc354083ac8924fad98e2e24"),
        Pack("am", "am", 36730123, "16a7dd25be899759c681947841406842d7687f32"),
        Pack("be", "be", 36771925, "4511fad2161cfce94c09f848f9a7ce9930f0c2af"),
        Pack("bn", "bn", 35834382, "ee34ebaeaf5d2688142e9a1fb9daab21744f19a0"),
    ]

    private let fm = FileManager.default
    private var installing = false
    #if canImport(TinyASR) && !targetEnvironment(macCatalyst)
    private var loaded: (id: String, model: Model)?
    #endif

    private init() {}

    func installedPackIDs() throws -> Set<String> {
        let root = try modelRoot()
        return Set(Self.packs.filter { isInstalled($0, at: root) }.map { $0.id })
    }

    func install(_ pack: Pack) async throws {
        guard Self.isAvailable else { throw Failure.engineUnavailable }
        guard !installing else { throw Failure.busy }
        let root = try modelRoot()
        if isInstalled(pack, at: root) { return }
        installing = true
        defer { installing = false }

        let staging = root.appendingPathComponent(".staging", isDirectory: true)
        if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let packFile = try await download(pack.asset, into: staging)
        let vadFile = try await materialize(Self.vad, from: root, into: staging)
        let paragraphFile = try await materialize(Self.paragraph, from: root, into: staging)
        try Task.checkCancellation()
        #if canImport(TinyASR) && !targetEnvironment(macCatalyst)
        // Confirm the real native engine can initialize the pack before publishing it.
        // Avoid retaining two models when switching packs on low-memory devices.
        loaded = nil
        do {
            let probe = try Model(asrURL: packFile, vadURL: vadFile, paragraphURL: paragraphFile, threads: 2)
            guard !probe.languages.isEmpty else { throw Failure.badModel }
        } catch {
            throw Failure.badModel
        }
        #endif
        try Task.checkCancellation()
        // Commit shared files before the pack: an interrupted install never shows
        // a partially downloaded pack as installed. All moves stay on one volume.
        for (asset, file) in [(Self.vad, vadFile), (Self.paragraph, paragraphFile)] {
            if file.deletingLastPathComponent() == staging {
                try commit(file, to: root.appendingPathComponent(asset.name))
            }
        }
        try commit(packFile, to: root.appendingPathComponent(pack.asset.name))
    }

    func remove(_ pack: Pack) throws {
        guard !installing else { throw Failure.busy }
        let root = try modelRoot()
        #if canImport(TinyASR) && !targetEnvironment(macCatalyst)
        if loaded?.id == pack.id { loaded = nil }
        #endif
        try removeIfPresent(root.appendingPathComponent(pack.asset.name))
        if !Self.packs.contains(where: { hasAsset($0.asset, at: root) }) {
            try removeIfPresent(root.appendingPathComponent(Self.vad.name))
            try removeIfPresent(root.appendingPathComponent(Self.paragraph.name))
        }
    }

    /// Accepts only a local file. Does not download weights, call Speech.framework,
    /// call a provider, or read/write a chat session. Callers must not fall back
    /// to another backend after selecting the offline mode.
    func transcribe(fileURL: URL) throws -> String {
        #if canImport(TinyASR) && !targetEnvironment(macCatalyst)
        try Task.checkCancellation()
        guard fileURL.isFileURL else { throw Failure.invalidAudio }
        let hasAccess = fileURL.startAccessingSecurityScopedResource()
        defer { if hasAccess { fileURL.stopAccessingSecurityScopedResource() } }
        guard (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              fm.isReadableFile(atPath: fileURL.path) else { throw Failure.invalidAudio }
        let defaults = UserDefaults.standard
        let packID = defaults.string(forKey: Self.packKey) ?? Self.defaultPackID
        let language = defaults.string(forKey: Self.languageKey) ?? Self.defaultLanguage
        guard let pack = Self.packs.first(where: { $0.id == packID }),
              pack.languages.contains(language) else { throw Failure.unsupportedLanguage }
        let root = try modelRoot()
        guard isInstalled(pack, at: root) else { throw Failure.modelMissing }
        let model: Model
        if let existing = loaded, existing.id == pack.id {
            model = existing.model
        } else {
            loaded = nil
            do {
                model = try Model(asrURL: root.appendingPathComponent(pack.asset.name),
                                  vadURL: root.appendingPathComponent(Self.vad.name),
                                  paragraphURL: root.appendingPathComponent(Self.paragraph.name), threads: 2)
            } catch {
                throw Failure.badModel
            }
            loaded = (pack.id, model)
        }
        guard model.languages.contains(language) else { throw Failure.unsupportedLanguage }
        let words = try model.transcribe(fileURL: fileURL, language: language)
        try Task.checkCancellation()
        let text = Word.render(words).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure.noSpeech }
        return text
        #else
        throw Failure.engineUnavailable
        #endif
    }

    func transcribe(wavData: Data) throws -> String {
        #if canImport(TinyASR) && !targetEnvironment(macCatalyst)
        try Task.checkCancellation()
        let pcm = try Self.pcm16kMono(from: wavData)
        let defaults = UserDefaults.standard
        let packID = defaults.string(forKey: Self.packKey) ?? Self.defaultPackID
        let language = defaults.string(forKey: Self.languageKey) ?? Self.defaultLanguage
        guard let pack = Self.packs.first(where: { $0.id == packID }), pack.languages.contains(language) else { throw Failure.unsupportedLanguage }
        let root = try modelRoot()
        guard isInstalled(pack, at: root) else { throw Failure.modelMissing }
        let model: Model
        if let existing = loaded, existing.id == pack.id {
            model = existing.model
        } else {
            loaded = nil
            do {
                model = try Model(asrURL: root.appendingPathComponent(pack.asset.name),
                                  vadURL: root.appendingPathComponent(Self.vad.name),
                                  paragraphURL: root.appendingPathComponent(Self.paragraph.name), threads: 2)
            } catch {
                throw Failure.badModel
            }
            loaded = (pack.id, model)
        }
        guard model.languages.contains(language) else { throw Failure.unsupportedLanguage }
        let recognizer = try model.makeStreamingRecognizer(language: language)
        var transcript = R29asr41Transcript()
        for start in stride(from: 0, to: pcm.count, by: 4096) {
            try Task.checkCancellation()
            let end = min(start + 4096, pcm.count)
            transcript.apply(try recognizer.push(Array(pcm[start..<end])))
        }
        try Task.checkCancellation()
        transcript.apply(try recognizer.finish())
        try Task.checkCancellation()
        let text = Word.render(transcript.finalWords).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure.noSpeech }
        return text
        #else
        throw Failure.engineUnavailable
        #endif
    }

    private static func pcm16kMono(from wav: Data) throws -> [Float] {
        guard wav.count >= 44,
              wav.prefix(4) == Data("RIFF".utf8), wav.subdata(in: 8..<12) == Data("WAVE".utf8),
              wav.subdata(in: 12..<16) == Data("fmt ".utf8), wav.subdata(in: 36..<40) == Data("data".utf8),
              readLE32(wav, at: 4) == UInt32(wav.count - 8), readLE32(wav, at: 16) == 16,
              readLE16(wav, at: 20) == 1, readLE16(wav, at: 22) == 1,
              readLE32(wav, at: 24) == 16_000, readLE32(wav, at: 28) == 32_000,
              readLE16(wav, at: 32) == 2, readLE16(wav, at: 34) == 16,
              readLE32(wav, at: 40) == UInt32(wav.count - 44), (wav.count - 44).isMultiple(of: 2) else {
            throw Failure.invalidWAV
        }
        let count = (wav.count - 44) / 2
        guard count > 0 else { throw Failure.invalidWAV }
        return wav.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            return (0..<count).map { index in
                let offset = 44 + index * 2
                let bits = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
                return Float(Int16(bitPattern: bits)) / 32768.0
            }
        }
    }

    private static func readLE16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readLE32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset]) | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16) | (UInt32(data[offset + 3]) << 24)
    }

    private func modelRoot() throws -> URL {
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var root = support.appendingPathComponent("R29TinyASR-" + Self.gitRevision, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        return root
    }

    private func hasAsset(_ asset: Asset, at root: URL) -> Bool {
        let file = root.appendingPathComponent(asset.name)
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
        return values.isRegularFile == true && (values.fileSize ?? 0) > 0
    }

    private func isInstalled(_ pack: Pack, at root: URL) -> Bool {
        hasAsset(pack.asset, at: root) && hasAsset(Self.vad, at: root) && hasAsset(Self.paragraph, at: root)
    }

    private func removeIfPresent(_ url: URL) throws {
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
    }

    private func commit(_ stagingFile: URL, to finalURL: URL) throws {
        if fm.fileExists(atPath: finalURL.path) {
            _ = try fm.replaceItemAt(finalURL, withItemAt: stagingFile)
        } else {
            try fm.moveItem(at: stagingFile, to: finalURL)
        }
    }

    private func materialize(_ asset: Asset, from root: URL, into staging: URL) async throws -> URL {
        if hasAsset(asset, at: root) { return root.appendingPathComponent(asset.name) }
        return try await download(asset, into: staging)
    }

    private func download(_ asset: Asset, into staging: URL) async throws -> URL {
        let path = "/models/" + asset.name + ".gz"
        let bases = ["https://raw.githubusercontent.com/dkaraush/tinyasr/" + Self.gitRevision,
                     "https://huggingface.co/TelegramMessenger/TinyASR/resolve/" + Self.hfRevision]
        let target = staging.appendingPathComponent(asset.name)
        // Ephemeral and cookie-free; requests contain only public weight names.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 300
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        for base in bases {
            try Task.checkCancellation()
            guard let url = URL(string: base + path) else { continue }
            do {
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                let (source, response) = try await session.download(for: request)
                defer { try? fm.removeItem(at: source) }
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      http.url?.scheme == "https",
                      try source.resourceValues(forKeys: [.fileSizeKey]).fileSize == asset.bytes else {
                    throw Failure.badDownload
                }
                try unpack(source, to: target, asset: asset)
                return target
            } catch {
                try? removeIfPresent(target)
                try Task.checkCancellation()
            }
        }
        throw Failure.badDownload
    }

    private func unpack(_ source: URL, to target: URL, asset: Asset) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard fm.createFile(atPath: target.path, contents: nil) else { throw Failure.badDownload }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        var hash = Insecure.SHA1()
        hash.update(data: Data(("blob " + String(asset.bytes)).utf8))
        hash.update(data: Data([UInt8(0)]))
        var stream = z_stream()
        guard inflateInit2_(&stream, MAX_WBITS + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw Failure.badDownload
        }
        defer { inflateEnd(&stream) }
        let chunkSize = 64 * 1024
        var scratch = [UInt8](repeating: 0, count: chunkSize)
        var consumed = 0
        var written = 0
        var ended = false
        while !ended {
            try Task.checkCancellation()
            guard let data = try input.read(upToCount: chunkSize), !data.isEmpty else { throw Failure.badDownload }
            consumed += data.count
            guard consumed <= asset.bytes else { throw Failure.badDownload }
            hash.update(data: data)
            try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                guard let bytes = buffer.bindMemory(to: Bytef.self).baseAddress else { throw Failure.badDownload }
                stream.next_in = UnsafeMutablePointer(mutating: bytes)
                stream.avail_in = uInt(data.count)
                repeat {
                    try Task.checkCancellation()
                    let previousInput = stream.avail_in
                    let status = scratch.withUnsafeMutableBufferPointer { (buffer: inout UnsafeMutableBufferPointer<UInt8>) in
                        stream.next_out = buffer.baseAddress
                        stream.avail_out = uInt(chunkSize)
                        return inflate(&stream, Z_NO_FLUSH)
                    }
                    let count = chunkSize - Int(stream.avail_out)
                    written += count
                    guard written <= 96 * 1024 * 1024 else { throw Failure.badDownload }
                    if count > 0 { try output.write(contentsOf: Data(scratch.prefix(count))) }
                    if status == Z_STREAM_END {
                        guard stream.avail_in == 0 else { throw Failure.badDownload }
                        ended = true
                        break
                    }
                    if status == Z_BUF_ERROR && stream.avail_in == 0 && count == 0 { break }
                    guard status == Z_OK, count > 0 || stream.avail_in < previousInput else { throw Failure.badDownload }
                } while stream.avail_in > 0 || stream.avail_out == 0
            }
        }
        let digest = hash.finalize().map { String(format: "%02x", Int($0)) }.joined()
        guard consumed == asset.bytes, written > 0, digest == asset.gitBlob else { throw Failure.badDownload }
        try output.synchronize()
    }
}
#if canImport(TinyASR) && !targetEnvironment(macCatalyst)
import TinyASR

/// Follows the streaming event contract: commits append, replacements overwrite confirmed text,
/// partials replace provisional text, and end-of-turn metadata is excluded from final output.
private struct R29asr41Transcript {
    private(set) var finalWords: [Word] = []
    private var partialWords: [Word] = []

    mutating func apply(_ events: [RecognitionEvent]) {
        for event in events {
            switch event.type {
            case "commit":
                finalWords.append(contentsOf: event.words ?? [])
                partialWords.removeAll(keepingCapacity: true)
            case "replace":
                finalWords = event.words ?? []
                partialWords.removeAll(keepingCapacity: true)
            case "partial":
                partialWords = event.open ?? event.tail ?? []
            case "eou":
                break
            default:
                break
            }
        }
    }
}
#endif
