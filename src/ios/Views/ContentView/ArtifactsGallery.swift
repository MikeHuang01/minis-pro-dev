//
//  ArtifactsGallery.swift
//  Minis - the Artifacts page (sidebar button beside Settings)
//
//  [T-artifacts] Every file the agent writes or edits is recorded here, so the
//  pages, documents, code and images it made can be found again in one place,
//  like Claude's Artifacts: a card per file with a preview, where it came from
//  and when it last changed; filters by pinned / type; search; and a full
//  preview (HTML runs live in a web view, the rest opens in Quick Look).
//

import QuickLook
import SwiftUI
import UIKit
import WebKit

// MARK: - Store

struct ArtifactRecord: Codable, Identifiable, Equatable {
    /// The Linux path the agent used — also the identity (one card per file).
    var id: String { linuxPath }
    let linuxPath: String
    /// Host file path relative to the app's home directory (the container
    /// path changes across installs), or absolute when outside it.
    var hostPath: String
    var sessionId: String?
    var createdAt: Date
    var updatedAt: Date
    var pinned: Bool = false

    var fileName: String { (linuxPath as NSString).lastPathComponent }
    var title: String {
        let base = (fileName as NSString).deletingPathExtension
        return base.isEmpty ? fileName : base
    }
    var ext: String { (fileName as NSString).pathExtension.lowercased() }
    var kind: ArtifactKind { ArtifactKind(ext: ext) }

    /// [T-artifacts-aux-filter] Files the agent wrote only to get the real
    /// deliverable done — tests, scratch / debug scripts, build files, logs,
    /// temp copies. A project used to show "main.cpp" next to "test.cpp" as
    /// two artifacts; only the deliverable belongs on the page.
    var isAuxiliary: Bool { Self.isAuxiliary(linuxPath: linuxPath) }

    static func isAuxiliary(linuxPath: String) -> Bool {
        let path = linuxPath.lowercased()
        let name = (path as NSString).lastPathComponent
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        if name.hasPrefix(".") { return true }
        let auxDirs = ["/tmp/", "/test/", "/tests/", "/__tests__/", "/spec/", "/specs/", "/node_modules/",
                       "/build/", "/dist/", "/.cache/", "/__pycache__/", "/.git/", "/scratch/", "/debug/",
                       "/out/", "/target/", "/.build/", "/var/tmp/"]
        if path.hasPrefix("/tmp/") || auxDirs.contains(where: { path.contains($0) }) { return true }
        let auxExts: Set<String> = ["log", "tmp", "bak", "orig", "swp", "o", "obj", "pyc", "class", "lock", "pid", "out", "rej"]
        if auxExts.contains(ext) { return true }
        let auxNames: Set<String> = ["makefile", "cmakelists.txt", "package.json", "package-lock.json",
                                     "requirements.txt", "setup.py", "setup.cfg", "pyproject.toml", "build.sh",
                                     "run.sh", "test.sh", "compile.sh", "conftest.py", "dockerfile", "tsconfig.json",
                                     "go.mod", "go.sum", "cargo.toml", "cargo.lock"]
        if auxNames.contains(name) { return true }
        let auxPrefixes = ["test_", "test-", "tests_", "tmp_", "tmp-", "temp_", "temp-", "scratch", "debug_",
                           "debug-", "check_", "check-", "verify_", "verify-", "try_", "probe_", "bench_", "demo_test"]
        if auxPrefixes.contains(where: { base.hasPrefix($0) }) { return true }
        let auxSuffixes = ["_test", "-test", ".test", "_tests", ".spec", "_spec", "-spec", "tests", "_tmp",
                           "_temp", "_debug", "_bak", "_old", "_backup", "_copy"]
        if auxSuffixes.contains(where: { base.hasSuffix($0) }) { return true }
        if ["test", "tests", "tmp", "temp", "debug", "scratch", "a", "foo", "bar"].contains(base) { return true }
        return false
    }

    var hostURL: URL {
        hostPath.hasPrefix("/")
            ? URL(fileURLWithPath: hostPath)
            : URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(hostPath)
    }
}

enum ArtifactKind: String, CaseIterable {
    case page, document, code, image, other

    init(ext: String) {
        switch ext {
        case "html", "htm", "svg": self = .page
        case "md", "markdown", "txt", "pdf", "doc", "docx", "rtf", "csv", "tsv", "xlsx", "pptx", "key", "pages", "numbers":
            self = .document
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tiff":
            self = .image
        case "swift", "py", "js", "ts", "tsx", "jsx", "json", "css", "sh", "c", "h", "cpp", "m", "go", "rs",
             "java", "kt", "rb", "php", "lua", "yaml", "yml", "toml", "xml", "sql":
            self = .code
        default: self = .other
        }
    }

    var label: String {
        switch self {
        case .page: return AppLocalized("Web Pages")
        case .document: return AppLocalized("Documents")
        case .code: return AppLocalized("Code")
        case .image: return AppLocalized("Images")
        case .other: return AppLocalized("Other")
        }
    }

    var symbol: String {
        switch self {
        case .page: return "play.circle"
        case .document: return "doc.text"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .image: return "photo"
        case .other: return "doc"
        }
    }
}

@MainActor
final class ArtifactStore: ObservableObject {
    static let shared = ArtifactStore()
    static let maxRecords = 1000

    @Published private(set) var records: [ArtifactRecord] = []
    private let fileURL: URL

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("artifacts.json")
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([ArtifactRecord].self, from: data) {
            records = decoded
        }
    }

    /// Relative to the home directory when inside it.
    private static func storedPath(_ url: URL) -> String {
        let home = NSHomeDirectory()
        let path = url.standardizedFileURL.path
        if path.hasPrefix(home + "/") { return String(path.dropFirst(home.count + 1)) }
        return path
    }

    /// Called after a successful file_write / file_edit.
    func record(linuxPath: String, hostURL: URL, sessionId: String?) {
        // [T-artifacts-aux-filter] Helper files are not artifacts.
        guard !ArtifactRecord.isAuxiliary(linuxPath: linuxPath) else { return }
        let now = Date()
        let stored = Self.storedPath(hostURL)
        if let i = records.firstIndex(where: { $0.linuxPath == linuxPath }) {
            records[i].hostPath = stored
            records[i].updatedAt = now
            if let sessionId { records[i].sessionId = sessionId }
        } else {
            records.append(ArtifactRecord(linuxPath: linuxPath, hostPath: stored, sessionId: sessionId,
                                          createdAt: now, updatedAt: now))
        }
        trimAndSave()
    }

    func togglePin(_ record: ArtifactRecord) {
        guard let i = records.firstIndex(of: record) else { return }
        records[i].pinned.toggle()
        save()
    }

    func remove(_ record: ArtifactRecord) {
        records.removeAll { $0.id == record.id }
        save()
    }

    /// Drops records whose file no longer exists.
    func pruneMissing() {
        let before = records.count
        records.removeAll { !FileManager.default.fileExists(atPath: $0.hostURL.path) }
        if records.count != before { save() }
    }

    private func trimAndSave() {
        if records.count > Self.maxRecords {
            records.sort { $0.updatedAt > $1.updatedAt }
            records = Array(records.prefix(Self.maxRecords))
        }
        save()
    }

    private func save() {
        let snapshot = records
        let url = fileURL
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}

// MARK: - Gallery

struct ArtifactsGalleryView: View {
    let onClose: () -> Void
    @ObservedObject private var store = ArtifactStore.shared
    @State private var scope: Scope = .all
    @State private var kind: ArtifactKind? = nil
    @State private var query = ""
    @State private var sessionTitles: [String: String] = [:]
    @State private var opened: ArtifactRecord?

    enum Scope { case all, pinned }

    private var shown: [ArtifactRecord] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return store.records
            .filter { $0.pinned || !$0.isAuxiliary }  // [T-artifacts-aux-filter]
            .filter { scope == .all || $0.pinned }
            .filter { kind == nil || $0.kind == kind }
            .filter { q.isEmpty || $0.fileName.lowercased().contains(q)
                || (sessionTitles[$0.sessionId ?? ""]?.lowercased().contains(q) ?? false) }
            .sorted { ($0.pinned ? 1 : 0, $0.updatedAt) > ($1.pinned ? 1 : 0, $1.updatedAt) }
    }

    var body: some View {
        CompatNavigationStack {
            ZStack(alignment: .bottom) {
                ScrollView {
                    LazyVStack(spacing: 14) {
                        if shown.isEmpty {
                            emptyState
                        }
                        ForEach(shown) { record in
                            ArtifactCard(record: record, sessionTitle: sessionTitles[record.sessionId ?? ""])
                                .onTapGesture { opened = record }
                                .contextMenu { menu(for: record) }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 90)
                }
                searchBar
            }
            .background(Color(UIColor.systemGroupedBackground).edgesIgnoringSafeArea(.all))
            .navigationTitle(LKey("Artifacts"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarLeading) {
                    Button(action: onClose) {
                        Image(systemName: CompatSymbol.resolve("xmark"))
                            .font(.system(size: 15, weight: .medium))
                    }
                    .accessibilityLabel(AppLocalized("Close"))
                }
                ToolbarItem(placement: .compatTopBarTrailing) {
                    filterMenu
                }
            }
        }
        .sheet(item: $opened) { record in
            ArtifactDetailView(record: record, sessionTitle: sessionTitles[record.sessionId ?? ""]) {
                opened = nil
            }
        }
        .onAppear {
            store.pruneMissing()
            loadSessionTitles()
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: CompatSymbol.resolve("square.on.square"))
                .font(.system(size: 34))
                .foregroundColor(.secondary)
            Text(AppLocalized("No artifacts yet"))
                .font(.headline)
            Text(AppLocalized("Pages, documents, code and images the agent writes show up here."))
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 80)
        .padding(.horizontal, 30)
    }

    private var filterMenu: some View {
        Menu {
            Button { scope = .all } label: {
                Label(AppLocalized("All"), systemImage: CompatSymbol.resolve(scope == .all ? "checkmark" : "square.on.square"))
            }
            Button { scope = .pinned } label: {
                Label(AppLocalized("Pinned"), systemImage: CompatSymbol.resolve(scope == .pinned ? "checkmark" : "pin"))
            }
            Divider()
            Button { kind = nil } label: {
                Label(AppLocalized("All Types"), systemImage: CompatSymbol.resolve(kind == nil ? "checkmark" : "square.grid.2x2"))
            }
            ForEach(ArtifactKind.allCases, id: \.self) { k in
                Button { kind = k } label: {
                    Label(k.label, systemImage: CompatSymbol.resolve(kind == k ? "checkmark" : k.symbol))
                }
            }
        } label: {
            Image(systemName: CompatSymbol.resolve("slider.vertical.3"))
                .font(.system(size: 16, weight: .medium))
        }
        .accessibilityLabel(AppLocalized("Filter"))
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: CompatSymbol.resolve("magnifyingglass"))
                .font(.system(size: 17, weight: .medium))
                .foregroundColor(.secondary)
            TextField(AppLocalized("Search"), text: $query)
                .font(.system(size: 17))
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: CompatSymbol.resolve("xmark.circle.fill"))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 50)
        .background(Capsule().fill(Color(UIColor.secondarySystemGroupedBackground)))
        .overlay(Capsule().stroke(Color(UIColor.separator).opacity(0.4), lineWidth: 0.5))
        .shadow(color: Color.black.opacity(0.08), radius: 12, y: 4)
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private func menu(for record: ArtifactRecord) -> some View {
        Button { store.togglePin(record) } label: {
            Label(record.pinned ? AppLocalized("Unpin") : AppLocalized("Pin"),
                  systemImage: CompatSymbol.resolve(record.pinned ? "pin.slash" : "pin"))
        }
        if let sid = record.sessionId {
            Button {
                onClose()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    NotificationCenter.default.post(name: .openSessionFromIntent, object: nil, userInfo: ["sessionId": sid])
                }
            } label: {
                Label(AppLocalized("Open Chat"), systemImage: CompatSymbol.resolve("bubble.left"))
            }
        }
        Button { ArtifactShare.present(record.hostURL) } label: {
            Label(AppLocalized("Share"), systemImage: CompatSymbol.resolve("square.and.arrow.up"))
        }
        CompatRoleButton(.destructive) { store.remove(record) } label: {
            Label(AppLocalized("Remove from Artifacts"), systemImage: CompatSymbol.resolve("trash"))
        }
    }

    private func loadSessionTitles() {
        let ids = Set(store.records.compactMap(\.sessionId)).subtracting(sessionTitles.keys)
        guard !ids.isEmpty else { return }
        Task { @MainActor in
            for id in ids {
                if let session = await ChatStore.shared.getSession(id) {
                    sessionTitles[id] = session.title
                }
            }
        }
    }
}

// MARK: - Card

private struct ArtifactCard: View {
    let record: ArtifactRecord
    let sessionTitle: String?

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f
    }()

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ArtifactThumbnail(record: record)
                .frame(width: 150, height: 104)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color(UIColor.separator).opacity(0.3), lineWidth: 0.5))
                .overlay(
                    Image(systemName: CompatSymbol.resolve(record.kind.symbol))
                        .font(.system(size: 15))
                        .foregroundColor(.secondary)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color(UIColor.secondarySystemGroupedBackground)))
                        .padding(6),
                    alignment: .bottomLeading
                )
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(verbatim: record.title)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(2)
                    if record.pinned {
                        Image(systemName: CompatSymbol.resolve("pin.fill"))
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }
                HStack(spacing: 5) {
                    Image(systemName: CompatSymbol.resolve("bubble.left"))
                        .font(.system(size: 12))
                    Text(verbatim: sessionTitle ?? "." + record.ext)
                        .lineLimit(1)
                }
                .font(.system(size: 14))
                .foregroundColor(.secondary)
                Spacer(minLength: 0)
                Text(AppLocalized("Edited \(Self.relative.localizedString(for: record.updatedAt, relativeTo: Date()))"))
                    .font(.system(size: 14))
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 24).fill(Color(UIColor.secondarySystemGroupedBackground)))
        .overlay(RoundedRectangle(cornerRadius: 24).stroke(Color(UIColor.separator).opacity(0.3), lineWidth: 0.5))
        .contentShape(RoundedRectangle(cornerRadius: 24))
    }
}

// MARK: - Thumbnail

private struct ArtifactThumbnail: View {
    let record: ArtifactRecord
    @State private var image: UIImage?
    @State private var snippet: String?

    var body: some View {
        ZStack {
            Color(UIColor.systemBackground)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else if let snippet {
                Text(verbatim: snippet)
                    .font(.system(size: 7, design: record.kind == .code ? .monospaced : .default))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(8)
            } else {
                Image(systemName: CompatSymbol.resolve(record.kind.symbol))
                    .font(.system(size: 26))
                    .foregroundColor(Color(UIColor.tertiaryLabel))
            }
        }
        .compatTask(id: record.hostURL) { await load() }
    }

    /// [R19.5] Image artifacts load through ThumbnailCache.shared (shared
    /// coalescing, `.fileDecode` lease, version invalidation) instead of a
    /// private global-queue downsample. Page snapshots and text snippets keep
    /// their existing paths.
    @MainActor
    private func load() async {
        guard image == nil, snippet == nil else { return }
        let url = record.hostURL
        switch record.kind {
        case .image:
            let img = await loadSharedThumbnail(for: url, maxSize: 400)
            guard !Task.isCancelled else { return }
            if let img { image = img }
        case .page:
            ArtifactThumbnails.shared.pageSnapshot(for: url) { image = $0 }
        default:
            let text = await Task.detached(priority: .utility) { () -> String in
                guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
                let data = handle.readData(ofLength: 1200)
                try? handle.close()
                return String(decoding: data, as: UTF8.self)
            }.value
            guard !Task.isCancelled else { return }
            snippet = text.isEmpty ? nil : text
        }
    }
}

/// Image downsampling and cached snapshots of HTML pages.
@MainActor
final class ArtifactThumbnails: NSObject, WKNavigationDelegate {
    static let shared = ArtifactThumbnails()
    private var cache: [URL: UIImage] = [:]
    private var queue: [(URL, (UIImage?) -> Void)] = []
    private var webView: WKWebView?
    private var current: (URL, (UIImage?) -> Void)?

    /// One page at a time in an off-screen web view; results are kept for
    /// the life of the process.
    func pageSnapshot(for url: URL, completion: @escaping (UIImage?) -> Void) {
        if let cached = cache[url] { completion(cached); return }
        queue.append((url, completion))
        startNext()
    }

    private func startNext() {
        guard current == nil, !queue.isEmpty else { return }
        let next = queue.removeFirst()
        if let cached = cache[next.0] { next.1(cached); startNext(); return }
        current = next
        let web = webView ?? {
            let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 270))
            w.navigationDelegate = self
            return w
        }()
        webView = web
        web.loadFileURL(next.0, allowingReadAccessTo: next.0.deletingLastPathComponent())
        // A page that never finishes loading must not block the queue.
        let url = next.0
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self, self.current?.0 == url else { return }
            self.finish(nil)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            // Give scripts and fonts a moment to draw.
            try? await Task.sleep(nanoseconds: 700_000_000)
            webView.takeSnapshot(with: nil) { image, _ in
                Task { @MainActor in self.finish(image) }
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finish(nil) }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finish(nil) }
    }

    private func finish(_ image: UIImage?) {
        guard let current else { return }
        self.current = nil
        if let image { cache[current.0] = image }
        current.1(image)
        startNext()
    }
}

// MARK: - Detail

private struct ArtifactDetailView: View {
    let record: ArtifactRecord
    let sessionTitle: String?
    let onClose: () -> Void
    @ObservedObject private var store = ArtifactStore.shared

    private var isPinned: Bool {
        store.records.first { $0.id == record.id }?.pinned ?? record.pinned
    }

    var body: some View {
        CompatNavigationStack {
            Group {
                if record.kind == .page {
                    ArtifactWebView(url: record.hostURL)
                } else if DelimitedTextDocument.supports(record.hostURL) {
                    DelimitedTextPreview(url: record.hostURL)
                } else if ArchivePreview.supports(record.hostURL.lastPathComponent) {
                    ArchivePreview(url: record.hostURL)
                } else {
                    ArtifactQuickLook(url: record.hostURL)
                }
            }
            .edgesIgnoringSafeArea(.bottom)
            .navigationTitle(Text(verbatim: record.title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarLeading) {
                    Button(action: onClose) {
                        Image(systemName: CompatSymbol.resolve("xmark"))
                            .font(.system(size: 15, weight: .medium))
                    }
                    .accessibilityLabel(AppLocalized("Close"))
                }
                ToolbarItem(placement: .compatTopBarTrailing) {
                    HStack(spacing: 16) {
                        Button { store.togglePin(record) } label: {
                            Image(systemName: CompatSymbol.resolve(isPinned ? "pin.fill" : "pin"))
                        }
                        .accessibilityLabel(isPinned ? AppLocalized("Unpin") : AppLocalized("Pin"))
                        Button { ArtifactShare.present(record.hostURL) } label: {
                            Image(systemName: CompatSymbol.resolve("square.and.arrow.up"))
                        }
                        .accessibilityLabel(AppLocalized("Share"))
                    }
                }
            }
        }
    }
}

private struct ArtifactWebView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView(frame: .zero)
        web.allowsBackForwardNavigationGestures = true
        web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

private struct ArtifactQuickLook: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

enum ArtifactShare {
    @MainActor
    static func present(_ url: URL) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        guard let top else { return }
        let activity = MinisSharePolicy.controller(items: [url])
        activity.popoverPresentationController?.sourceView = top.view
        activity.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
        top.present(activity, animated: true)
    }
}
