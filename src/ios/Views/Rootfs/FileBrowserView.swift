//
//  FileBrowserView.swift
//  MinisApp
//
//  File browser for exploring and exporting files from the rootfs
//

import SwiftUI
import UIKit
import QuickLook
import WebKit
import FileProvider

enum FileSortKey: String, CaseIterable, Identifiable {
    case name
    case modified
    case size
    case kind

    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .name: return "Name"
        case .modified: return "Date Modified"
        case .size: return "Size"
        case .kind: return "Kind"
        }
    }
}

struct FileBrowserView: View {
    @Environment(\.presentationMode) private var presentationMode
    @StateObject private var viewModel: FileBrowserViewModel
    @AppStorage("fileBrowser.sortKey") private var sortKeyRaw: String = FileSortKey.name.rawValue
    @AppStorage("fileBrowser.sortAscending") private var sortAscending: Bool = true
    @AppStorage("fileBrowser.foldersFirst") private var foldersFirst: Bool = true
    /// Show files whose name starts with `.` (and macOS-flagged hidden
    /// items). Off by default so the listing matches typical Unix `ls`
    /// behaviour; persisted across app launches via UserDefaults.
    /// (T-hidden-files 74b70818)
    @AppStorage("fileBrowser.showHidden") private var showHidden: Bool = false
    @State private var exportingFile: FileItem?
    @State private var showExportSheet = false
    @State private var previewingFile: FileItem?
    @State private var showImportPicker = false
    @State private var itemToDelete: FileItem?
    @State private var moveOrCopyItem: FileItem?
    @State private var moveOrCopyMode: MoveOrCopyMode = .move
    @State private var successMessage = ""
    @State private var showSuccess = false
    /// Lightweight "Copied" toast for Copy Absolute Path. Separate from
    /// `showSuccess` (which drives a blocking .alert for move/copy-to); this
    /// is a self-dismissing capsule. [T-ios-copy-abs-path-copied-toast]
    @State private var copiedToast = false
    /// [T-browser-download-ux-v2] Filename to scroll to and briefly highlight
    /// after the first listing loads (downloads panel "Show in Files").
    private let highlightFileName: String?
    @State private var highlightActive = false
    @State private var didLocateHighlight = false
    /// [T-device-file-browser] Move picked in the directory picker while
    /// browsing the real device root; held until the user confirms the
    /// full source/destination paths.
    @State private var pendingDeviceMove: PendingDeviceMove?
    /// Runtime-environment sheet supplies its own Done action.
    private let showsCloseButton: Bool

    enum MoveOrCopyMode { case move, copy }

    // [T-device-file-browser]
    private struct PendingDeviceMove {
        let item: FileItem
        let destination: URL
    }

    init(rootPath: URL? = nil, initialPath: URL? = nil, rootLabel: String? = nil,
         highlightFileName: String? = nil, showsCloseButton: Bool = true) {
        let path = rootPath ?? RootfsManager.shared.rootfsPath
        self.highlightFileName = highlightFileName
        self.showsCloseButton = showsCloseButton
        _viewModel = StateObject(wrappedValue: FileBrowserViewModel(rootPath: path, initialPath: initialPath, rootLabel: rootLabel))
    }

    var body: some View {
        VStack(spacing: 0) {
            // Path breadcrumb
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    // [T-file-browser-up] A dedicated "up one level" control:
                    // breadcrumb taps inside the horizontal scroll were easy
                    // to miss on iOS 14/15.
                    if viewModel.canGoBack {
                        Button(action: { viewModel.goBack() }) {
                            Image(systemName: CompatSymbol.resolve("chevron.left"))
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.blue)
                                .frame(width: 28, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(Text(AppLocalized("Back")))
                    }
                    ForEach(Array(viewModel.pathComponents.enumerated()), id: \.offset) { index, _ in
                        Button(action: {
                            viewModel.navigateToPathComponent(at: index)
                        }) {
                            Text(viewModel.pathComponents[index])
                                .font(.caption)
                                .foregroundColor(.blue)
                        }
                        if index < viewModel.pathComponents.count - 1 {
                            Image(systemName: CompatSymbol.resolve("chevron.right"))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
            .background(Color(UIColor.secondarySystemBackground))

            // File list
            if viewModel.isLoading {
                Spacer()
                ProgressView("Loading...")
                Spacer()
            } else if viewModel.permissionDenied {
                // [T-device-file-browser] EPERM/EACCES on the listed directory
                // (common on the device root): say so instead of showing an
                // "Empty folder" that isn't actually empty.
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: CompatSymbol.resolve("lock"))
                        .font(.system(size: 48))
                        .foregroundColor(.secondary)
                    Text(AppLocalized("Permission denied"))
                        .foregroundColor(.secondary)
                    Text(viewModel.currentDirectoryDisplayPath)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
                Spacer()
            } else if viewModel.items.isEmpty {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: CompatSymbol.resolve("folder"))
                        .font(.system(size: 48))
                        .foregroundColor(.secondary)
                    Text(AppLocalized("Empty folder"))
                        .foregroundColor(.secondary)
                }
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    List {
                        ForEach(viewModel.items) { item in
                            FileBrowserRow(item: item, viewModel: viewModel, itemToDelete: $itemToDelete) {
                                if item.isDirectory {
                                    viewModel.navigateTo(item)
                                } else {
                                    previewingFile = item
                                }
                            } onExport: {
                                exportingFile = item
                                showExportSheet = true
                            } onMove: {
                                moveOrCopyItem = item
                                moveOrCopyMode = .move
                            } onCopy: {
                                moveOrCopyItem = item
                                moveOrCopyMode = .copy
                            } onCopiedPath: {
                                showCopiedToast()
                            }
                            .id(item.id)
                            // [T-browser-download-ux-v2] Transient locate
                            // highlight (downloads panel "Show in Files").
                            .listRowBackground(
                                highlightActive && item.name == highlightFileName
                                    ? Color.accentColor.opacity(0.18)
                                    : nil
                            )
                        }
                    }
                    .listStyle(.plain)
                    .onAppear { locateHighlightTarget(proxy: proxy) }
                    .onChange(of: viewModel.items.map(\.name)) { _ in
                        locateHighlightTarget(proxy: proxy)
                    }
                }
            }
        }
        .navigationTitle(LKey("Files"))
        .navigationBarTitleDisplayMode(.inline)
        // [T-ios-copy-abs-path-copied-toast] Self-dismissing "Copied" capsule.
        .overlay(Group {
            if copiedToast {
                Label(LKey("Copied"), systemImage: CompatSymbol.resolve("checkmark.circle.fill"))
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .compatBackground(.black.opacity(0.8), in: Capsule())
                    .padding(.bottom, 32)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }, alignment: .bottom)
        .animation(.spring(response: 0.3), value: copiedToast)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                if showsCloseButton {
                    Button(AppLocalized("Close")) {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }
            // T-hidden-files a3e7f1d0: trailing toolbar collapsed to a
            // single ⋯ menu. Previously surfaced Sort / Import (+) /
            // Parent-dir (up.doc) as three separate buttons; users
            // ignored the menu icon, accidentally tapped Import while
            // trying to switch sort, etc. All functional actions now live
            // under one entry point so the chrome stays consistent with
            // the rest of the app's "... overflow" pattern.
            ToolbarItem(placement: .navigationBarTrailing) {
                moreMenu
            }
        }
        .sheet(isPresented: $showExportSheet) {
            if let file = exportingFile {
                DocumentExportView(fileURL: file.url)
            }
        }
        .compatAlert(AppLocalized("Error"), isPresented: $viewModel.showError,
            message: viewModel.errorMessage) {

            CompatAlertAction(AppLocalized("OK"), role: .cancel) {

            }
        }
        .compatAlert(
            "Delete \"\(itemToDelete?.name ?? "")\"?",
            isPresented: Binding(
                get: { itemToDelete != nil },
                set: { if !$0 { itemToDelete = nil } }
            ),
            // [T-device-file-browser] Device root: name the full path.
            message: deleteAlertMessage) {

            CompatAlertAction(AppLocalized("Delete"), role: .destructive) {
                if let item = itemToDelete {
                    viewModel.deleteItem(item)
                    itemToDelete = nil
                }

            }
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {
                itemToDelete = nil 
            }
        }
        .sheet(item: $previewingFile) { file in
            FilePreviewSheet(item: file)
        }
        .sheet(isPresented: $showImportPicker) {
            FileImportPicker { urls in
                // [T-device-file-browser] Device root asks before overwriting.
                if viewModel.isDeviceRoot {
                    viewModel.requestDeviceImport(urls)
                } else {
                    viewModel.importFiles(urls)
                }
            }
        }
        .sheet(item: $moveOrCopyItem) { item in
            let minisPath = viewModel.rootPath.appendingPathComponent("var/minis")
            // [T-device-file-browser] The device root has no /var/minis; start
            // the picker in the folder being browsed instead.
            let initial: URL? = viewModel.isDeviceRoot
                ? viewModel.currentDirectory
                : (FileManager.default.fileExists(atPath: minisPath.path) ? minisPath : nil)
            CompatNavigationStack {
                DirectoryPickerView(
                    rootPath: viewModel.rootPath,
                    rootLabel: viewModel.rootLabel,
                    initialPath: initial,
                    excludedURL: item.url,
                    title: moveOrCopyMode == .move ? "Move to…" : "Copy to…"
                ) { destinationDir in
                    let destName = viewModel.displayPath(for: destinationDir)
                    if moveOrCopyMode == .move {
                        if viewModel.isDeviceRoot {
                            // [T-device-file-browser] Confirm with full paths
                            // first; delayed so the alert isn't presented
                            // while this sheet is still dismissing (iOS 14).
                            let request = PendingDeviceMove(item: item, destination: destinationDir)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                pendingDeviceMove = request
                            }
                        } else if viewModel.moveItem(item, to: destinationDir) {
                            successMessage = "Moved \"\(item.name)\" to \(destName)"
                            showSuccess = true
                        }
                    } else {
                        if viewModel.copyItem(item, to: destinationDir) {
                            successMessage = "Copied \"\(item.name)\" to \(destName)"
                            showSuccess = true
                        }
                    }
                    moveOrCopyItem = nil
                    viewModel.loadItems()
                }
            }
        }
        .compatAlert(AppLocalized("Done"), isPresented: $showSuccess,
            message: successMessage) {

            CompatAlertAction(AppLocalized("OK"), role: .cancel) {

            }
        }
        // [T-device-file-browser] Device-root confirmations and notices. The
        // dismiss setters clear state on the next runloop turn so an action
        // handler still sees its request whichever order SwiftUI runs them in.
        .compatAlert(
            AppLocalized("Confirm Move"),
            isPresented: Binding(
                get: { pendingDeviceMove != nil },
                set: { if !$0 { DispatchQueue.main.async { pendingDeviceMove = nil } } }
            ),
            message: deviceMoveAlertMessage) {

            CompatAlertAction(AppLocalized("Move"), role: .destructive) {
                if let request = pendingDeviceMove {
                    pendingDeviceMove = nil
                    let destName = viewModel.displayPath(for: request.destination)
                    viewModel.deviceMove(request.item, to: request.destination) { note in
                        var message = "Moved \"\(request.item.name)\" to \(destName)"
                        if let note = note { message += "\n\n" + note }
                        successMessage = message
                        showSuccess = true
                    }
                }
            }
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {
                pendingDeviceMove = nil
            }
        }
        .compatAlert(
            AppLocalized("Replace Existing Files?"),
            isPresented: Binding(
                get: { !viewModel.pendingImportConflicts.isEmpty },
                set: { if !$0 { DispatchQueue.main.async { viewModel.cancelPendingImport() } } }
            ),
            message: viewModel.importConfirmationMessage) {

            CompatAlertAction(AppLocalized("Replace"), role: .destructive) {
                viewModel.confirmPendingImport()
            }
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {
                viewModel.cancelPendingImport()
            }
        }
        .compatAlert(AppLocalized("Done"), isPresented: $viewModel.showNotice,
            message: viewModel.noticeMessage) {

            CompatAlertAction(AppLocalized("OK"), role: .cancel) {

            }
        }
        .modifier(SortSyncModifier(
            sortKeyRaw: sortKeyRaw,
            sortAscending: sortAscending,
            foldersFirst: foldersFirst,
            showHidden: showHidden,
            apply: syncSort
        ))
    }

    private var currentSortKey: FileSortKey {
        FileSortKey(rawValue: sortKeyRaw) ?? .name
    }

    // [T-device-file-browser] Alert messages, kept out of `body`'s modifier
    // chain to keep type-checking cheap.
    private var deleteAlertMessage: String {
        guard let item = itemToDelete else { return "" }
        return viewModel.deleteConfirmationMessage(for: item)
    }

    private var deviceMoveAlertMessage: String {
        guard let request = pendingDeviceMove else { return "" }
        return viewModel.moveConfirmationMessage(for: request.item, to: request.destination)
    }

    /// Show the "Copied" toast and auto-dismiss it after ~1.5s.
    /// [T-ios-copy-abs-path-copied-toast]
    private func showCopiedToast() {
        copiedToast = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            copiedToast = false
        }
    }

    /// [T-browser-download-ux-v2] Scroll to `highlightFileName` once the
    /// listing contains it, then flash the row background and let it fade.
    /// One-shot: later listing refreshes (sort changes, edits) don't re-jump.
    private func locateHighlightTarget(proxy: ScrollViewProxy) {
        guard let target = highlightFileName, !didLocateHighlight,
              let item = viewModel.items.first(where: { $0.name == target }) else { return }
        didLocateHighlight = true
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.3)) {
                proxy.scrollTo(item.id, anchor: .center)
                highlightActive = true
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                withAnimation(.easeOut(duration: 0.6)) { highlightActive = false }
            }
        }
    }

    private func syncSort() {
        let listingChanged = viewModel.showHidden != showHidden
        viewModel.showHidden = showHidden
        viewModel.updateSort(key: currentSortKey, ascending: sortAscending, foldersFirst: foldersFirst)
        // Toggling showHidden changes which entries appear in the listing,
        // not just the sort order — reload from disk so newly-included /
        // newly-excluded dotfiles surface immediately.
        if listingChanged {
            viewModel.loadItems()
        }
    }

    /// Trailing-toolbar `⋯` menu. Holds every functional action so the
    /// toolbar stays at one entry point. Order: navigation (go-to-parent
    /// when applicable) → create/import → display options (sort, hidden
    /// files). T-hidden-files a3e7f1d0.
    private var moreMenu: some View {
        Menu {
            if viewModel.canGoBack {
                Button {
                    viewModel.goBack()
                } label: {
                    Label(LKey("Go to Parent Folder"), systemImage: CompatSymbol.resolve("arrow.up.doc"))
                }
                Divider()
            }
            Button {
                showImportPicker = true
            } label: {
                Label(LKey("Import File"), systemImage: CompatSymbol.resolve("plus"))
            }
            Divider()
            Picker(selection: $sortKeyRaw) {
                ForEach(FileSortKey.allCases) { key in
                    Text(key.label).tag(key.rawValue)
                }
            } label: {
                Text(AppLocalized("Sort By"))
            }
            Button {
                sortAscending.toggle()
            } label: {
                Label(
                    sortAscending ? "Ascending" : "Descending",
                    systemImage: CompatSymbol.resolve(sortAscending ? "arrow.up" : "arrow.down")
                )
            }
            Toggle(isOn: $foldersFirst) {
                Label(LKey("Folders First"), systemImage: CompatSymbol.resolve("folder"))
            }
            Toggle(isOn: $showHidden) {
                Label(
                    showHidden ? "Hide Hidden Files" : "Show Hidden Files",
                    systemImage: CompatSymbol.resolve(showHidden ? "eye.slash" : "eye")
                )
            }
        } label: {
            Image(systemName: CompatSymbol.resolve("ellipsis.circle"))
        }
    }
}

private struct SortSyncModifier: ViewModifier {
    let sortKeyRaw: String
    let sortAscending: Bool
    let foldersFirst: Bool
    let showHidden: Bool
    let apply: () -> Void

    func body(content: Content) -> some View {
        content
            .onAppear(perform: apply)
            .onChange(of: sortKeyRaw) { _ in apply() }
            .onChange(of: sortAscending) { _ in apply() }
            .onChange(of: foldersFirst) { _ in apply() }
            .onChange(of: showHidden) { _ in apply() }
    }
}

// MARK: - File Preview

private enum RichPreviewKind {
    case markdown
    case html
    case text
    case quickLook
    case info
}

private func richPreviewKind(for item: FileItem) -> RichPreviewKind {
    if item.isDirectory { return .info }
    let url = item.isSymlink ? item.url.resolvingSymlinksInPath() : item.url
    let ext = url.pathExtension.lowercased()
    switch ext {
    case "md", "markdown", "mdown", "mkd":
        return .markdown
    case "html", "htm", "xhtml":
        return .html
    case "txt", "log", "json", "xml", "yaml", "yml", "toml", "ini", "conf", "cfg",
         "sh", "bash", "zsh", "fish", "py", "rb", "js", "mjs", "cjs", "ts", "tsx",
         "jsx", "swift", "c", "cc", "cpp", "cxx", "h", "hh", "hpp", "m", "mm",
         "go", "rs", "java", "kt", "kts", "gradle", "groovy", "scala", "clj",
         "php", "pl", "lua", "r", "sql", "css", "scss", "less", "vue", "svelte",
         "dart", "ex", "exs", "erl", "hs", "ml", "fs", "fsx", "csv", "tsv",
         "env", "dockerfile", "makefile", "mk", "cmake", "patch", "diff":
        return .text
    default:
        // Files with no extension often are text (Dockerfile, Makefile, README, LICENSE).
        if ext.isEmpty {
            let name = url.lastPathComponent.lowercased()
            if ["dockerfile", "makefile", "readme", "license", "licence",
                "changelog", "authors", "copying", "notice", "todo"].contains(name) {
                return .text
            }
        }
        if QLPreviewController.canPreview(url as NSURL) {
            return .quickLook
        }
        return .info
    }
}

private struct FilePreviewSheet: View {
    let item: FileItem
    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        CompatNavigationStack {
            content
                .navigationTitle(item.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .compatTopBarTrailing) {
                        Button(AppLocalized("Done")) { presentationMode.wrappedValue.dismiss() }
                    }
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        let resolved = item.isSymlink ? item.url.resolvingSymlinksInPath() : item.url
        if resolved.pathExtension.lowercased() == "pdf" {
            MinisPDFPreviewView(url: resolved)
        } else if !item.isDirectory && DelimitedTextDocument.supports(resolved) {
            DelimitedTextPreview(url: resolved)
        } else if !item.isDirectory && ArchivePreview.supports(resolved.lastPathComponent) {
            ArchivePreview(url: resolved)
        } else {
            switch richPreviewKind(for: item) {
            case .markdown:
                MarkdownFilePreview(url: resolved, item: item)
            case .html:
                HTMLFilePreview(url: resolved)
            case .text:
                TextFilePreview(url: resolved, item: item)
            case .quickLook:
                QuickLookPreview(url: resolved)
            case .info:
                FileInfoView(item: item)
            }
        }
    }
}

// MARK: - Markdown preview (reuses Chat's SelectableMarkdownView)

private struct MarkdownFilePreview: View {
    let url: URL
    let item: FileItem
    @State private var loadState: LoadState = .loading
    @State private var renderMode: Mode = .rendered

    enum Mode { case rendered, source }
    enum LoadState {
        case loading
        case loaded(String)
        case failed(String)
    }

    var body: some View {
        Group {
            switch loadState {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let msg):
                FileLoadErrorView(item: item, message: msg)
            case .loaded(let text):
                ScrollView {
                    Group {
                        if renderMode == .rendered {
                            SelectableMarkdownView(markdown: text)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                        } else {
                            Text(text)
                                .font(.system(.footnote, design: .monospaced))
                                .compatTextSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(16)
                        }
                    }
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .compatTopBarLeading) {
                if case .loaded = loadState {
                    // Single toggle button, NOT a segmented Picker.
                    //
                    // A `.segmented` Picker asks for the width of all its
                    // segments, but a toolbar item on iOS 26's Liquid Glass
                    // bar is laid out as one round glass button. The control
                    // got squeezed into that circular slot and drew both
                    // segments on top of each other — the reported "two
                    // overlapping, distorted icons" (screenshot
                    // /tmp/md_preview_toggle_bug.jpg), not an animation stuck
                    // mid-transition.
                    //
                    // A plain Button showing ONE icon is what a toolbar slot
                    // is shaped for, and it matches the icon-swap toggles
                    // used elsewhere in the app. The icon shows the mode you
                    // will switch TO, which is the convention for a toggle
                    // that has no separate label.
                    Button {
                        renderMode = (renderMode == .rendered) ? .source : .rendered
                    } label: {
                        Image(systemName: CompatSymbol.resolve(renderMode == .rendered
                              ? "chevron.left.forwardslash.chevron.right"
                              : "doc.richtext"))
                    }
                    .accessibilityLabel(renderMode == .rendered
                                        ? Text(AppLocalized("Show Source"))
                                        : Text(AppLocalized("Show Rendered")))
                }
            }
        }
        .compatTask { await load() }
    }

    private func load() async {
        let url = self.url
        let result: LoadState = await Task.detached(priority: .userInitiated) {
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                // A Markdown file is rendered into SwiftUI/TextKit below; do not
                // map an unbounded user file into memory on a tap.
                let data = try handle.read(upToCount: 8 * 1024 * 1024) ?? Data()
                let text = String(data: data, encoding: .utf8)
                    ?? String(data: data, encoding: .isoLatin1)
                    ?? ""
                return .loaded(text)
            } catch {
                return .failed(error.localizedDescription)
            }
        }.value
        if case .loaded(let text) = result {
            // Rough pre-render formula count so we can correlate the
            // MathRenderScheduler burst log below with a specific file
            // when triaging slow previews.
            let inlineDollars = text.reduce(0) { $0 + ($1 == "$" ? 1 : 0) }
            let blockMarkers = text.components(separatedBy: "$$").count / 2
            let inlineApprox = max(0, inlineDollars - blockMarkers * 2) / 2
            AppLogger(category: "MdFilePreview").info("[MdPreview] open file=\(url.lastPathComponent) bytes=\(text.utf8.count) ~inline=\(inlineApprox) ~block=\(blockMarkers)")
        }
        await MainActor.run { self.loadState = result }
    }
}

// MARK: - HTML preview (WKWebView loading the local file)

private struct HTMLFilePreview: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.setURLSchemeHandler(BrowserUseManager.sharedMinisSchemeHandler, forURLScheme: "minis")
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - Plain text / source code preview

private struct TextFilePreview: View {
    let url: URL
    let item: FileItem
    @State private var loadState: MarkdownFilePreview.LoadState = .loading

    var body: some View {
        Group {
            switch loadState {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let msg):
                FileLoadErrorView(item: item, message: msg)
            case .loaded(let text):
                ScrollView(.vertical) {
                    Text(text.isEmpty ? " " : text)
                        .font(.system(.footnote, design: .monospaced))
                        .compatTextSelection(.enabled)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
            }
        }
        .compatTask { await load() }
    }

    private func load() async {
        let url = self.url
        // Cap at 2 MB for safety — large files fall through to QuickLook elsewhere.
        let result: MarkdownFilePreview.LoadState = await Task.detached(priority: .userInitiated) {
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: 2 * 1024 * 1024) ?? Data()
                let text = String(data: data, encoding: .utf8)
                    ?? String(data: data, encoding: .isoLatin1)
                    ?? ""
                return .loaded(text)
            } catch {
                return .failed(error.localizedDescription)
            }
        }.value
        await MainActor.run { self.loadState = result }
    }
}

private struct FileLoadErrorView: View {
    let item: FileItem
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: CompatSymbol.resolve("exclamationmark.triangle"))
                .font(.system(size: 48))
                .foregroundColor(.secondary)
            Text(AppLocalized("Could not read file"))
                .font(.headline)
            Text(message)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

private struct FileInfoView: View {
    let item: FileItem

    private var fileAttributes: [(String, String)] {
        let fm = FileManager.default
        var rows: [(String, String)] = []
        rows.append(("Name", item.name))
        rows.append(("Size", item.formattedSize))

        let ext = item.url.pathExtension
        if !ext.isEmpty {
            rows.append(("Type", ext.uppercased()))
        }

        if let attrs = try? fm.attributesOfItem(atPath: item.url.path) {
            if let created = attrs[.creationDate] as? Date {
                rows.append(("Created", Self.dateFormatter.string(from: created)))
            }
            if let modified = attrs[.modificationDate] as? Date {
                rows.append(("Modified", Self.dateFormatter.string(from: modified)))
            }
        }

        rows.append(("Path", item.url.path))
        return rows
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    Image(systemName: CompatSymbol.resolve(item.iconName))
                        .font(.system(size: 48))
                        .foregroundColor(.secondary)
                    Text(AppLocalized("Preview not available"))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            }

            Section(header: Text(LKey("File Info"))) {
                ForEach(fileAttributes, id: \.0) { key, value in
                    HStack(alignment: .top) {
                        Text(key)
                            .foregroundColor(.secondary)
                            .frame(width: 80, alignment: .leading)
                        Text(value)
                            .compatTextSelection(.enabled)
                    }
                }
            }
        }
    }
}

// MARK: - File Browser Row (with per-row delete confirmation)

private struct FileBrowserRow: View {
    let item: FileItem
    @ObservedObject var viewModel: FileBrowserViewModel
    @Binding var itemToDelete: FileItem?
    let onTap: () -> Void
    let onExport: () -> Void
    let onMove: () -> Void
    let onCopy: () -> Void
    /// Called after the guest path is placed on the clipboard, so the parent
    /// can show the "Copied" toast. [T-ios-copy-abs-path-copied-toast]
    var onCopiedPath: () -> Void = {}

    @State private var showAddWebApp = false

    private var isHTML: Bool {
        guard !item.isDirectory else { return false }
        let ext = (item.name as NSString).pathExtension.lowercased()
        return ext == "html" || ext == "htm"
    }

    var body: some View {
        FileItemRow(item: item, onTap: onTap, onExport: onExport)
            .contextMenu {
                Button {
                    // [T-ios-file-context-copy-abs-path] Copy the file's guest
                    // absolute path (e.g. /var/minis/workspace/.../L3_0001.png)
                    // to the system clipboard. displayPath() is the same
                    // host-URL → guest-path mapping the breadcrumb uses, so we
                    // reuse it instead of reconstructing the path by hand.
                    UIPasteboard.general.string = viewModel.displayPath(for: item.url)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onCopiedPath()
                } label: {
                    Label(LKey("Copy Absolute Path"), systemImage: CompatSymbol.resolve("document.on.clipboard"))
                }
                Button { onCopy() } label: {
                    Label(LKey("Copy to…"), systemImage: CompatSymbol.resolve("doc.on.doc"))
                }
                Button { onMove() } label: {
                    Label(LKey("Move to…"), systemImage: CompatSymbol.resolve("folder"))
                }
                Divider()
                if !item.isDirectory {
                    Button { onExport() } label: {
                        Label(LKey("Export"), systemImage: CompatSymbol.resolve("square.and.arrow.up"))
                    }
                    if isHTML {
                        // WebApp entry point — file browser surfaces both
                        // shared and mounted folders, so this single hook
                        // covers two of the three required entry points.
                        Button {
                            showAddWebApp = true
                        } label: {
                            Label(LKey("Add to Home Screen"), systemImage: CompatSymbol.resolve("rectangle.stack.badge.plus"))
                        }
                    }
                }
                CompatRoleButton(.destructive) {
                    itemToDelete = item
                } label: {
                    Label(LKey("Delete"), systemImage: CompatSymbol.resolve("trash"))
                }
            }
            .compatSwipeActions(edge: .trailing, allowsFullSwipe: false) {

                CompatSwipeAction(AppLocalized("Delete"), systemImage: CompatSymbol.resolve("trash"), role: .destructive) {
                    itemToDelete = item
                }
            }
            .sheet(isPresented: $showAddWebApp) {
                // The browser exposes already-resolved host URLs via
                // FileItem.url, so we hand the URL straight to the sheet
                // without going through minis:// resolution.
                WebAppAddToHomeSheet(htmlURL: item.url, sourceSessionId: nil)
            }
    }
}

// MARK: - File Item Row

struct FileItemRow: View {
    let item: FileItem
    let onTap: () -> Void
    let onExport: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            // Icon
            ZStack(alignment: .bottomLeading) {
                Image(systemName: CompatSymbol.resolve(item.iconName))
                    .font(.title2)
                    .foregroundColor(item.isDirectory ? .blue : .secondary)
                if item.isSymlink {
                    Image(systemName: CompatSymbol.resolve("arrow.turn.right.down"))
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.orange)
                        .offset(x: -4, y: 2)
                }
            }
            .frame(width: 32)

            // Name and info
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.body)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    if !item.isDirectory {
                        Text(item.formattedSize)
                    }
                    if item.modificationDate != nil {
                        if !item.isDirectory {
                            Text(AppLocalized("·"))
                        }
                        Text(item.formattedDate)
                    }
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }

            Spacer()

            // Export button for files
            if !item.isDirectory {
                Button(action: onExport) {
                    Image(systemName: CompatSymbol.resolve("square.and.arrow.up"))
                        .foregroundColor(.blue)
                }
                .buttonStyle(.borderless)
            }

            // Chevron for directories
            if item.isDirectory {
                Image(systemName: CompatSymbol.resolve("chevron.right"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            onTap()
        }
    }
}

// MARK: - Document Export View

/// [T-file-browser-export-share-sheet] Presents the SYSTEM share sheet for a
/// file, so the user chooses what to do (Save to Files, AirDrop, open in
/// another app, …) rather than being forced straight into the Files "save to"
/// picker. Previously this used `UIDocumentPickerViewController(forExporting:)`,
/// which can ONLY save to Files — the reported "分享按钮实际是保存" behavior.
///
/// The source lives on the rootfs/fakefs, which isn't a stable URL the share
/// extensions can read, so we stage a copy in tmp first (mirrors the old
/// export path), then hand it to `UIActivityViewController` (reusing
/// `MinisShareSheet.sanitizedShareURL` for the ShareKit UTI crash mitigation).
struct DocumentExportView: UIViewControllerRepresentable {
    let fileURL: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        // Stage a stable copy in tmp so the share target can read it.
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent(fileURL.lastPathComponent)
        try? FileManager.default.removeItem(at: staged)
        // [T-device-file-browser] If staging fails (e.g. a device file the
        // copy can't reproduce), share the original rather than a missing URL.
        let source = (try? FileManager.default.copyItem(at: fileURL, to: staged)) != nil ? staged : fileURL
        let shareURL = MinisShareSheet.sanitizedShareURL(source) ?? source
        return MinisSharePolicy.controller(items: [shareURL])
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - View Model

class FileBrowserViewModel: ObservableObject {
    @Published var items: [FileItem] = []
    @Published var isLoading = false
    @Published var showError = false
    @Published var errorMessage = ""
    @Published var pathComponents: [String] = []
    /// [T-device-file-browser] The current directory could not be listed
    /// because of EPERM/EACCES; the view shows "Permission denied" inline
    /// instead of an empty folder.
    @Published var permissionDenied = false
    /// [T-device-file-browser] Informational alert (backup notes after a
    /// device-root delete/import).
    @Published var showNotice = false
    @Published var noticeMessage = ""
    /// [T-device-file-browser] Device-root import waiting for the user to
    /// confirm overwriting `pendingImportConflicts` (full device paths).
    @Published var pendingImportConflicts: [String] = []
    private var pendingImportURLs: [URL] = []

    var sortKey: FileSortKey = .name
    var sortAscending: Bool = true
    var foldersFirst: Bool = true
    /// When false, entries whose name starts with `.` are hidden from the
    /// listing (Unix convention). Toggled by the Settings entry in the
    /// sort menu; persisted by the SwiftUI side via `@AppStorage`.
    var showHidden: Bool = false
    private var rawItems: [FileItem] = []

    let rootPath: URL
    let rootLabel: String
    private var currentPath: URL
    private var pathHistory: [URL] = []

    var canGoBack: Bool {
        currentPath.path != rootPath.path
    }

    /// [T-device-file-browser] True when browsing the real device filesystem
    /// (rootPath "/", TrollStore / jailbreak installs) instead of the Linux
    /// rootfs. Paths shown/copied are then real device paths, and destructive
    /// actions go through SystemWriteBackup plus extra guards.
    var isDeviceRoot: Bool {
        rootPath.path == "/"
    }

    /// [T-device-file-browser] The logical directory being listed.
    var currentDirectory: URL {
        currentPath
    }

    /// [T-device-file-browser] Path of the current directory as the user
    /// knows it: the real path on the device root, the guest path otherwise.
    var currentDirectoryDisplayPath: String {
        if isDeviceRoot { return currentPath.standardized.path }
        let root = rootPath.standardized.path
        let cur = currentPath.standardized.path
        guard cur.hasPrefix(root) else { return rootLabel }
        return join(rootLabel, String(cur.dropFirst(root.count)))
    }

    init(rootPath: URL, initialPath: URL? = nil, rootLabel: String? = nil) {
        // Use standardized (not resolvingSymlinks) to normalize trailing slashes etc.
        self.rootPath = rootPath.standardized
        self.rootLabel = rootLabel ?? rootPath.lastPathComponent
        if let initialPath = initialPath?.standardized,
           initialPath.path.hasPrefix(self.rootPath.path) {
            self.currentPath = initialPath
        } else {
            self.currentPath = self.rootPath
        }
        updatePathComponents()
        loadItems()
    }

    func loadItems() {
        isLoading = true

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            do {
                // Resolve symlinks so contentsOfDirectory works on bind-mounted dirs
                // (e.g. /var/minis/attachments -> Library/MinisChat/...)
                let resolvedPath = self.currentPath.resolvingSymlinksInPath()
                // Note: we deliberately do NOT bulk-prefetch iCloud placeholder
                // files here. A large iCloud folder could contain thousands of
                // files, and kicking off that many simultaneous downloads just
                // to display file sizes is a bandwidth/storage hazard. Files
                // are downloaded on demand when the user opens them.
                // Drop FileManager's `.skipsHiddenFiles` option: it filters by
                // the macOS hidden flag AND dotfiles together, with no
                // user-toggleable override. The "Show Hidden Files" toggle
                // owns this decision now — we pull the full directory and
                // filter dotfiles ourselves when `showHidden == false`.
                let contents = try FileManager.default.contentsOfDirectory(
                    at: resolvedPath,
                    includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                    options: []
                )

                let showHiddenLocal = self.showHidden
                let fileItems = contents.compactMap { url -> FileItem? in
                    if !showHiddenLocal && url.lastPathComponent.hasPrefix(".") {
                        return nil
                    }
                    return FileItem(url: url)
                }

                DispatchQueue.main.async {
                    self.rawItems = fileItems
                    self.applySort()
                    self.permissionDenied = false
                    self.isLoading = false
                }
            } catch {
                // [T-device-file-browser] Drop the previous directory's rows so
                // a failed listing never shows stale entries, and report
                // permission errors inline rather than as an alert.
                let denied = FileBrowserViewModel.isPermissionError(error)
                DispatchQueue.main.async {
                    self.rawItems = []
                    self.applySort()
                    self.permissionDenied = denied
                    if !denied {
                        self.errorMessage = error.localizedDescription
                        self.showError = true
                    }
                    self.isLoading = false
                }
            }
        }
    }

    func updateSort(key: FileSortKey, ascending: Bool, foldersFirst: Bool) {
        self.sortKey = key
        self.sortAscending = ascending
        self.foldersFirst = foldersFirst
        applySort()
    }

    func applySort() {
        let key = sortKey
        let ascending = sortAscending
        let foldersFirst = self.foldersFirst
        items = rawItems.sorted { a, b in
            if foldersFirst, a.isDirectory != b.isDirectory {
                return a.isDirectory
            }
            let order: ComparisonResult
            switch key {
            case .name:
                order = a.name.localizedCaseInsensitiveCompare(b.name)
            case .modified:
                let da = a.modificationDate ?? .distantPast
                let db = b.modificationDate ?? .distantPast
                order = da == db ? a.name.localizedCaseInsensitiveCompare(b.name)
                                 : (da < db ? .orderedAscending : .orderedDescending)
            case .size:
                if a.size == b.size {
                    order = a.name.localizedCaseInsensitiveCompare(b.name)
                } else {
                    order = a.size < b.size ? .orderedAscending : .orderedDescending
                }
            case .kind:
                let ka = a.isDirectory ? "" : a.url.pathExtension.lowercased()
                let kb = b.isDirectory ? "" : b.url.pathExtension.lowercased()
                if ka == kb {
                    order = a.name.localizedCaseInsensitiveCompare(b.name)
                } else {
                    order = ka.localizedCaseInsensitiveCompare(kb)
                }
            }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    func deleteItem(_ item: FileItem) {
        // [T-device-file-browser] Real device files: backup + guards, and
        // never follow a symlink to delete its target.
        if isDeviceRoot {
            deviceDelete(item)
            return
        }
        let fm = FileManager.default
        do {
            // For symlinks, also try removing the resolved target
            if item.isSymlink {
                let resolved = item.url.resolvingSymlinksInPath()
                try? MountedFolderCoordinator.remove(at: resolved)
            }
            // Remove the item (or symlink) at the logical path.
            // Use the path relative to currentPath to ensure we hit the right file
            // in case the URL was resolved differently.
            let logicalURL = currentPath.resolvingSymlinksInPath().appendingPathComponent(item.name)
            let removedURL: URL
            if fm.fileExists(atPath: logicalURL.path) {
                try MountedFolderCoordinator.remove(at: logicalURL)
                removedURL = logicalURL
            } else {
                try MountedFolderCoordinator.remove(at: item.url)
                removedURL = item.url
            }
            if let linux = linuxPath(for: removedURL) {
                RootfsManager.shared.removeFakefsPath(linux)
                // If the deleted file lived under one of the FileProvider-exposed
                // trees (/var/minis/{shared,skills,memory}/...), the Files app has
                // a cached enumeration of the parent folder that is now stale.
                // The underlying storage is a bind mount into the App Group
                // container, so the file is already gone from disk — we just need
                // to tell the FileProvider to re-enumerate the parent.
                Self.signalFileProviderParent(forLinuxPath: linux)
            }
            // iCloud Sync: if the removed file lives under a session's
            // workspace tree (Library/MinisChat/minis/<sid>/...), queue
            // a SessionFile cloud-delete so peers stop seeing it.
            Self.queueSessionFileCloudDelete(forRemovedURL: removedURL)
            loadItems()
        } catch {
            errorMessage = "Cannot delete \"\(item.name)\": \(error.localizedDescription)"
            showError = true
        }
    }

    /// Maps a Linux path under `/var/minis/{shared,skills,memory}/...` to the
    /// parent-folder identifier used by the FileProvider extension, and asks the
    /// system to re-enumerate that folder so the Files app drops the stale entry.
    /// Linux paths outside those three trees are not exposed by the FileProvider
    /// and are skipped.
    private static let fileProviderExposedRoots: [String: NSFileProviderItemIdentifier] = [
        "/var/minis/shared":  NSFileProviderItemIdentifier("shared"),
        "/var/minis/skills":  NSFileProviderItemIdentifier("skills"),
        "/var/minis/memory":  NSFileProviderItemIdentifier("memory"),
    ]

    private static func signalFileProviderParent(forLinuxPath linux: String) {
        var parentID: NSFileProviderItemIdentifier? = nil
        for (linuxRoot, rootID) in fileProviderExposedRoots {
            // Exact match: deleting the top-level folder itself signals the root.
            if linux == linuxRoot {
                parentID = .rootContainer
                break
            }
            let prefix = linuxRoot + "/"
            guard linux.hasPrefix(prefix) else { continue }
            let relative = String(linux.dropFirst(prefix.count))
            // Derive the parent directory inside the exposed tree.
            let parentRelative = (relative as NSString).deletingLastPathComponent
            if parentRelative.isEmpty {
                // File sits directly under the exposed root (e.g. shared/foo.txt)
                parentID = rootID
            } else {
                // File sits in a nested folder (e.g. shared/sub/foo.txt)
                parentID = NSFileProviderItemIdentifier("\(rootID.rawValue)/\(parentRelative)")
            }
            break
        }
        guard let targetID = parentID else { return }

        let domainIdentifier = NSFileProviderDomainIdentifier("com.openminis.app.files")
        NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
            guard let domain = domains.first(where: { $0.identifier == domainIdentifier }) else {
                return
            }
            NSFileProviderManager(for: domain)?.signalEnumerator(for: targetID) { _ in }
        }
    }

    /// If `removedURL` lives inside a session's per-session minis directory
    /// (`Library/MinisChat/minis/<sid>/<subdir>/<rel>`), queue a SessionFile
    /// cloud-delete so peer devices stop seeing the file. Silent when the URL
    /// is outside any session tree (e.g. shared/skills/memory deletes — those
    /// are not SessionFile-scoped) or when sync isn't configured.
    private static func queueSessionFileCloudDelete(forRemovedURL removedURL: URL) {
        let baseURL = ChatStore.shared.minisBaseURL
            .resolvingSymlinksInPath().standardized
        let removed = removedURL.resolvingSymlinksInPath().standardized
        let basePath = baseURL.path
        let removedPath = removed.path
        let prefix = basePath + "/"
        guard removedPath.hasPrefix(prefix) else { return }

        let after = String(removedPath.dropFirst(prefix.count))
        // Layout: "<sid>/<subdir>/<rest>". Need at least sid + subdir + 1
        // path component to constitute a SessionFile recordId.
        let parts = after.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return }
        let sid = String(parts[0])
        let rel = String(parts[1])
        guard !sid.isEmpty, !rel.isEmpty else { return }

        // Only the session-scoped subdirs are SessionFiles. Filter early
        // so global trees (memory/skills/shared) and stray dirs don't
        // produce phantom cloud deletes.
        let firstSlash = rel.firstIndex(of: "/")
        let subdir: String = firstSlash.map { String(rel[..<$0]) } ?? rel
        let scoped: Set<String> = ["workspace", "attachments", "browser", "offloads"]
        guard scoped.contains(subdir) else { return }

        let traceLogger = AppLogger(category: "SessionFileTracker")
        traceLogger.info("[SessionFileTracker] FileBrowser delete → cloud delete queued: sid=\(sid.prefix(8)) rel=\(rel.prefix(80))")
        Task.detached(priority: .utility) {
            await ChatStore.shared.markSessionFileForCloudDeletion(
                sessionId: sid, relPath: rel)
            // Drain any tracker entry for the same path so a stale
            // upsert event recorded just before the user-driven delete
            // doesn't race the explicit op=delete row we just queued.
            _ = await SessionFileChangeTracker.shared.drainSession(sid)
            if #available(iOS 17.0, *) {
                await MainActor.run { SyncCore.shared.scheduleSend() }
            }
        }
    }

    /// Emit an `[FPSyncTrace]` line describing a host-filesystem write/copy/move
    /// that lands inside one of the three FileProvider-exposed roots
    /// (shared/skills/memory). Stays silent for writes outside those trees so
    /// the log doesn't get noisy when the user is just browsing the rootfs.
    /// Filenames are deliberately omitted — only structural info is logged.
    static func tracePotentialFPWrite(op: String, destURL: URL, srcURL: URL? = nil) {
        let fm = FileManager.default
        let dest = destURL.resolvingSymlinksInPath().standardized.path
        let roots: [(String, URL)] = [
            ("shared", AIChatViewModel.minisSharedPersistentDir),
            ("skills", AIChatViewModel.minisSkillsPersistentDir),
            ("memory", AIChatViewModel.minisMemoryPersistentDir),
        ]
        for (key, rootURL) in roots {
            let rootPath = rootURL.resolvingSymlinksInPath().standardized.path
            guard dest == rootPath || dest.hasPrefix(rootPath + "/") else { continue }
            let depth: Int = {
                if dest == rootPath { return 0 }
                let rel = String(dest.dropFirst(rootPath.count + 1))
                return rel.split(separator: "/").count
            }()
            let exists = fm.fileExists(atPath: dest)
            let size = (try? fm.attributesOfItem(atPath: dest)[.size] as? UInt64) ?? 0
            AppLogger(category: "FPSyncTrace").info("[FPSyncTrace] FileBrowser op=\(op) root=\(key) depth=\(depth) bytes=\(size) exists=\(exists)")
            return
        }
    }

    @discardableResult
    func moveItem(_ item: FileItem, to destinationDir: URL) -> Bool {
        let fm = FileManager.default
        let resolvedDest = destinationDir.resolvingSymlinksInPath()
        let destURL = resolvedDest.appendingPathComponent(item.name)
        do {
            if fm.fileExists(atPath: destURL.path) {
                errorMessage = "A file named \"\(item.name)\" already exists in the destination."
                showError = true
                return false
            }
            let srcURL = currentPath.resolvingSymlinksInPath().appendingPathComponent(item.name)
            try MountedFolderCoordinator.move(from: srcURL, to: destURL)
            if let srcLinux = linuxPath(for: srcURL) {
                RootfsManager.shared.removeFakefsPath(srcLinux)
            }
            RootfsManager.shared.registerSubtreeInMetaDB(hostRoot: destURL)
            Self.tracePotentialFPWrite(op: "move", destURL: destURL, srcURL: srcURL)
            loadItems()
            return true
        } catch {
            errorMessage = "Cannot move \"\(item.name)\": \(error.localizedDescription)"
            showError = true
            return false
        }
    }

    @discardableResult
    func copyItem(_ item: FileItem, to destinationDir: URL) -> Bool {
        let fm = FileManager.default
        let resolvedDest = destinationDir.resolvingSymlinksInPath()
        let destURL = resolvedDest.appendingPathComponent(item.name)
        do {
            if fm.fileExists(atPath: destURL.path) {
                errorMessage = "A file named \"\(item.name)\" already exists in the destination."
                showError = true
                return false
            }
            let srcURL = currentPath.resolvingSymlinksInPath().appendingPathComponent(item.name)
            try MountedFolderCoordinator.copy(from: srcURL, to: destURL)
            RootfsManager.shared.registerSubtreeInMetaDB(hostRoot: destURL)
            Self.tracePotentialFPWrite(op: "copy", destURL: destURL, srcURL: srcURL)
            loadItems()
            return true
        } catch {
            errorMessage = "Cannot copy \"\(item.name)\": \(error.localizedDescription)"
            showError = true
            return false
        }
    }

    func displayPath(for url: URL) -> String {
        // [T-device-file-browser] Device root: the real absolute path, not a
        // guest path prefixed with rootLabel.
        if isDeviceRoot {
            return devicePath(for: url)
        }
        // [T-ios-copy-abs-path-varminis-rooted] Primary path: reconstruct the
        // guest path from `currentPath` (the LOGICAL, un-symlink-resolved
        // directory we're browsing, e.g. `.../data/var/minis/browser`) + the
        // item's filename, relative to `rootPath`.
        //
        // Why this is the reliable source: `loadItems()` lists
        // `currentPath.resolvingSymlinksInPath()`, so each `item.url` is already
        // symlink-RESOLVED. For a bind-mounted subdir like `/var/minis/browser`
        // (an APFS symlink → `.../Library/MinisChat/minis/<sid>/browser`) the
        // resolved item URL lands OUTSIDE the rootfs `data/` tree, so BOTH the
        // resolved-prefix and raw-prefix checks below miss and the function fell
        // through to `url.lastPathComponent` — copying just the filename
        // (`0419….jpg`) instead of `/var/minis/browser/0419….jpg`.
        // `currentPath` is never symlink-resolved (init standardizes; navigateTo
        // appends names), so `currentPath` relative to `rootPath` is always the
        // true guest directory regardless of bind mounts.
        let rawRootEarly = rootPath.standardized.path
        let curStd = currentPath.standardized.path
        if curStd == rawRootEarly || curStd.hasPrefix(rawRootEarly + "/") {
            let relDir = String(curStd.dropFirst(rawRootEarly.count))   // "" or "/var/minis/browser"
            let full = join(rootLabel, relDir)
            return join(full, url.lastPathComponent)
        }
        // [T-ios-copy-abs-path-fullpath] Fallbacks (kept for any item URL not
        // under currentPath). `item.url` is symlink-RESOLVED; compare in the
        // resolved namespace so the prefix matches.
        let rootStd = rootPath.resolvingSymlinksInPath().standardized.path
        let urlStd = url.resolvingSymlinksInPath().standardized.path
        if urlStd.hasPrefix(rootStd) {
            return join(rootLabel, String(urlStd.dropFirst(rootStd.count)))
        }
        // [T-ios-copy-abs-path-fullpath] Bind-mounted subtrees (attachments →
        // MinisChat container) resolve OUTSIDE the rootfs `data/` tree, so the
        // resolved prefix check above won't match them. Fall back to the
        // UN-resolved namespace: the listing keeps the logical `/var/minis/…`
        // path on the URL before symlink resolution would diverge.
        let rawRoot = rootPath.standardized.path
        let rawURL = url.standardized.path
        if rawURL.hasPrefix(rawRoot) {
            return join(rootLabel, String(rawURL.dropFirst(rawRoot.count)))
        }
        // Last resort: at least keep the filename rather than returning an
        // empty string. This should be unreachable for files listed here.
        return url.lastPathComponent
    }

    /// [T-ios-copy-abs-path-fullpath] Join the guest `rootLabel` with a
    /// relative remainder, collapsing the slash seam so a `rootLabel` of "/"
    /// plus a rel of "/var/minis/x" yields "/var/minis/x" (not "//var/minis/x")
    /// — important now that the result is copied to the clipboard as a real
    /// path, not just shown as a cosmetic breadcrumb.
    private func join(_ label: String, _ rel: String) -> String {
        if rel.isEmpty { return label }
        if label.hasSuffix("/") && rel.hasPrefix("/") {
            return label + rel.dropFirst()
        }
        if !label.hasSuffix("/") && !rel.hasPrefix("/") {
            return label + "/" + rel
        }
        return label + rel
    }

    func importFiles(_ urls: [URL]) {
        let fm = FileManager.default
        let destDir = currentPath.resolvingSymlinksInPath()
        var failCount = 0
        for url in urls {
            guard url.startAccessingSecurityScopedResource() else { failCount += 1; continue }
            defer { url.stopAccessingSecurityScopedResource() }
            let destURL = destDir.appendingPathComponent(url.lastPathComponent)
            do {
                if fm.fileExists(atPath: destURL.path) {
                    try MountedFolderCoordinator.remove(at: destURL)
                    if let destLinux = linuxPath(for: destURL) {
                        RootfsManager.shared.removeFakefsPath(destLinux)
                    }
                }
                try MountedFolderCoordinator.copy(from: url, to: destURL)
                RootfsManager.shared.registerSubtreeInMetaDB(hostRoot: destURL)
                Self.tracePotentialFPWrite(op: "import", destURL: destURL, srcURL: url)
            } catch {
                failCount += 1
            }
        }
        if failCount > 0 {
            errorMessage = "Failed to import \(failCount) file(s)."
            showError = true
        }
        loadItems()
    }

    // MARK: - Device root [T-device-file-browser]

    /// Real absolute device path for `url`. Children of the listed directory
    /// keep the logical spelling the user navigated (`/var/mobile/x`) rather
    /// than the symlink-resolved one (`/private/var/mobile/x`).
    func devicePath(for url: URL) -> String {
        let parent = FileBrowserViewModel.withoutPrivatePrefix(url.deletingLastPathComponent().standardized.path)
        let logicalDir = currentPath.standardized.path
        if parent == FileBrowserViewModel.withoutPrivatePrefix(logicalDir)
            || parent == FileBrowserViewModel.withoutPrivatePrefix(currentPath.resolvingSymlinksInPath().standardized.path) {
            return currentPath.appendingPathComponent(url.lastPathComponent).standardized.path
        }
        return url.standardized.path
    }

    func deleteConfirmationMessage(for item: FileItem) -> String {
        guard isDeviceRoot else {
            return "\(item.formattedSize) · This action cannot be undone."
        }
        return devicePath(for: item.url) + "\n\n"
            + AppLocalized("This changes the real device filesystem. Files are backed up first when possible; folders are not.")
    }

    func moveConfirmationMessage(for item: FileItem, to destinationDir: URL) -> String {
        let source = devicePath(for: item.url)
        let destination = join(devicePath(for: destinationDir), item.name)
        return source + "\n→ " + destination + "\n\n"
            + AppLocalized("This changes the real device filesystem. Files are backed up first when possible; folders are not.")
    }

    var importConfirmationMessage: String {
        pendingImportConflicts.joined(separator: "\n") + "\n\n"
            + AppLocalized("These files will be overwritten. The originals are backed up first when possible.")
    }

    /// Delete on the device root. Runs off the main thread because
    /// `SystemWriteBackup.backupBeforeWrite` copies the file (blocking I/O).
    private func deviceDelete(_ item: FileItem) {
        let shownPath = devicePath(for: item.url)
        // The entry itself (for a symlink: the link, never its target).
        let target = currentPath.resolvingSymlinksInPath().appendingPathComponent(item.name)
        let isLink = item.isSymlink
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var failure: String?
            var note: String?
            if !isLink, FileBrowserViewModel.isNonEmptyDirectory(target),
               !FileBrowserViewModel.isUnderVarMobile(shownPath), !FileBrowserViewModel.isUnderVarMobile(target.standardized.path) {
                failure = AppLocalized("Refusing to delete the non-empty folder \(shownPath): only folders inside /var/mobile can be deleted together with their contents.")
            } else {
                note = SystemWriteBackup.backupBeforeWrite(target, tool: "file_browser")
                if let note = note, FileBrowserViewModel.isFailedBackupNote(note) {
                    // No copy could be kept — don't destroy the only one.
                    failure = note
                } else {
                    do {
                        try MountedFolderCoordinator.remove(at: target)
                    } catch {
                        failure = "Cannot delete \"\(item.name)\": \(error.localizedDescription)"
                    }
                }
            }
            let finalFailure = failure
            let finalNote = note
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let failure = finalFailure {
                    self.errorMessage = failure
                    self.showError = true
                } else {
                    // Browsing into the app's own rootfs from "/" still keeps
                    // fakefs meta.db / FileProvider / sync bookkeeping right.
                    if let linux = self.linuxPath(for: target) {
                        RootfsManager.shared.removeFakefsPath(linux)
                        FileBrowserViewModel.signalFileProviderParent(forLinuxPath: linux)
                    }
                    FileBrowserViewModel.queueSessionFileCloudDelete(forRemovedURL: target)
                    if let note = finalNote {
                        self.noticeMessage = note
                        self.showNotice = true
                    }
                }
                self.loadItems()
            }
        }
    }

    /// Move on the device root (after the view's confirmation). The source is
    /// backed up first; non-empty folders outside /var/mobile are refused.
    /// `completion` runs on the main thread only on success, with the
    /// backup note if any.
    func deviceMove(_ item: FileItem, to destinationDir: URL, completion: @escaping (String?) -> Void) {
        let shownPath = devicePath(for: item.url)
        let srcURL = currentPath.resolvingSymlinksInPath().appendingPathComponent(item.name)
        let destURL = destinationDir.resolvingSymlinksInPath().appendingPathComponent(item.name)
        let isLink = item.isSymlink
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fm = FileManager.default
            var failure: String?
            var note: String?
            let srcIsDirectory = !isLink && FileBrowserViewModel.isDirectory(srcURL)
            if fm.fileExists(atPath: destURL.path) {
                failure = "A file named \"\(item.name)\" already exists in the destination."
            } else if srcIsDirectory, FileBrowserViewModel.isNonEmptyDirectory(srcURL),
                      !FileBrowserViewModel.isUnderVarMobile(shownPath), !FileBrowserViewModel.isUnderVarMobile(srcURL.standardized.path) {
                failure = AppLocalized("Refusing to move the non-empty folder \(shownPath): only folders inside /var/mobile can be moved together with their contents.")
            } else {
                note = SystemWriteBackup.backupBeforeWrite(srcURL, tool: "file_browser")
                if let note = note, FileBrowserViewModel.isFailedBackupNote(note) {
                    failure = note
                } else {
                    // Journal the new location too (files only — a "new"
                    // directory entry would let a restore wipe the subtree).
                    if !srcIsDirectory {
                        _ = SystemWriteBackup.backupBeforeWrite(destURL, tool: "file_browser")
                    }
                    do {
                        try MountedFolderCoordinator.move(from: srcURL, to: destURL)
                    } catch {
                        failure = "Cannot move \"\(item.name)\": \(error.localizedDescription)"
                    }
                }
            }
            let finalFailure = failure
            let finalNote = note
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let failure = finalFailure {
                    self.errorMessage = failure
                    self.showError = true
                } else {
                    if let srcLinux = self.linuxPath(for: srcURL) {
                        RootfsManager.shared.removeFakefsPath(srcLinux)
                    }
                    RootfsManager.shared.registerSubtreeInMetaDB(hostRoot: destURL)
                    FileBrowserViewModel.tracePotentialFPWrite(op: "move", destURL: destURL, srcURL: srcURL)
                    completion(finalNote)
                }
                self.loadItems()
            }
        }
    }

    /// Import picked files into the current device directory. Asks first
    /// (with full paths) when any of them would overwrite an existing entry.
    func requestDeviceImport(_ urls: [URL]) {
        let destDir = currentPath
        let conflicts = urls.compactMap { url -> String? in
            let dest = destDir.resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent)
            guard FileManager.default.fileExists(atPath: dest.path) else { return nil }
            return destDir.appendingPathComponent(url.lastPathComponent).standardized.path
        }
        guard !conflicts.isEmpty else {
            deviceImport(urls)
            return
        }
        pendingImportURLs = urls
        // Delayed so the alert isn't presented while the picker sheet is
        // still dismissing (dropped silently on iOS 14).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.pendingImportConflicts = conflicts
        }
    }

    func confirmPendingImport() {
        let urls = pendingImportURLs
        pendingImportURLs = []
        pendingImportConflicts = []
        guard !urls.isEmpty else { return }
        deviceImport(urls)
    }

    func cancelPendingImport() {
        pendingImportURLs = []
        pendingImportConflicts = []
    }

    private func deviceImport(_ urls: [URL]) {
        let destDir = currentPath.resolvingSymlinksInPath()
        let logicalDir = currentPath
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fm = FileManager.default
            var failCount = 0
            var messages: [String] = []
            var imported: [(dest: URL, src: URL)] = []
            for url in urls {
                // Unsandboxed installs can read most picks without a scope;
                // only stop what was actually started.
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let destURL = destDir.appendingPathComponent(url.lastPathComponent)
                let shownPath = logicalDir.appendingPathComponent(url.lastPathComponent).standardized.path
                let destExists = fm.fileExists(atPath: destURL.path)
                if destExists, FileBrowserViewModel.isNonEmptyDirectory(destURL),
                   !FileBrowserViewModel.isUnderVarMobile(shownPath), !FileBrowserViewModel.isUnderVarMobile(destURL.standardized.path) {
                    failCount += 1
                    messages.append(AppLocalized("Refusing to delete the non-empty folder \(shownPath): only folders inside /var/mobile can be deleted together with their contents."))
                    continue
                }
                // Back up what is overwritten; journal new files as new.
                if destExists || !FileBrowserViewModel.isDirectory(url) {
                    if let note = SystemWriteBackup.backupBeforeWrite(destURL, tool: "file_browser") {
                        if FileBrowserViewModel.isFailedBackupNote(note) {
                            failCount += 1
                            messages.append(note)
                            continue
                        }
                        messages.append(note)
                    }
                }
                do {
                    if destExists {
                        try MountedFolderCoordinator.remove(at: destURL)
                    }
                    try MountedFolderCoordinator.copy(from: url, to: destURL)
                    imported.append((dest: destURL, src: url))
                } catch {
                    failCount += 1
                    messages.append("\(shownPath): \(error.localizedDescription)")
                }
            }
            let importedDone = imported
            let failTotal = failCount
            let notes = messages
            DispatchQueue.main.async {
                guard let self = self else { return }
                for entry in importedDone {
                    if let destLinux = self.linuxPath(for: entry.dest) {
                        RootfsManager.shared.removeFakefsPath(destLinux)
                    }
                    RootfsManager.shared.registerSubtreeInMetaDB(hostRoot: entry.dest)
                    FileBrowserViewModel.tracePotentialFPWrite(op: "import", destURL: entry.dest, srcURL: entry.src)
                }
                if failTotal > 0 {
                    self.errorMessage = (["Failed to import \(failTotal) file(s)."] + notes).joined(separator: "\n\n")
                    self.showError = true
                } else if !notes.isEmpty {
                    self.noticeMessage = notes.joined(separator: "\n\n")
                    self.showNotice = true
                }
                self.loadItems()
            }
        }
    }

    /// EPERM / EACCES, whether surfaced as a Cocoa or POSIX error.
    static func isPermissionError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoPermissionError {
            return true
        }
        func isPOSIXDenied(_ e: NSError) -> Bool {
            e.domain == NSPOSIXErrorDomain && (e.code == Int(EPERM) || e.code == Int(EACCES))
        }
        if isPOSIXDenied(ns) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isPOSIXDenied(underlying)
        }
        return false
    }

    /// `backupBeforeWrite` reports a failed copy only through its note text.
    private static func isFailedBackupNote(_ note: String) -> Bool {
        note.hasPrefix("[backup] failed")
    }

    /// `/private/var/...` and `/var/...` are the same tree on iOS.
    private static func withoutPrivatePrefix(_ path: String) -> String {
        if path.hasPrefix("/private/var/") || path == "/private/var" {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    private static func isUnderVarMobile(_ path: String) -> Bool {
        withoutPrivatePrefix(path).hasPrefix("/var/mobile/")
    }

    /// Follows symlinks (callers check `isSymlink` first where it matters).
    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// True for a directory with at least one entry. An unreadable directory
    /// counts as non-empty so the guard errs on the safe side.
    private static func isNonEmptyDirectory(_ url: URL) -> Bool {
        guard isDirectory(url) else { return false }
        guard let children = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
            return true
        }
        return !children.isEmpty
    }

    /// Convert a host-filesystem URL under `rootPath` to its corresponding Linux
    /// path inside the fakefs (e.g. `.../alpine-rootfs/data/root/foo` → `/root/foo`).
    /// Returns nil when the URL is not under the fakefs `data/` tree — callers
    /// should skip meta.db updates in that case (e.g. when browsing the rootfs
    /// container directory itself, or mounted iCloud folders).
    private func linuxPath(for hostURL: URL) -> String? {
        let dataPrefix = RootfsManager.shared.dataPath.standardized.path
        let std = hostURL.standardized.path
        if std == dataPrefix { return "/" }
        guard std.hasPrefix(dataPrefix + "/") else { return nil }
        return String(std.dropFirst(dataPrefix.count))
    }

    func navigateTo(_ item: FileItem) {
        guard item.isDirectory else { return }
        pathHistory.append(currentPath)
        // Use appendingPathComponent instead of item.url directly to preserve
        // the logical path within rootPath. Using item.url.standardizedFileURL
        // would resolve symlinks, breaking path prefix checks when bind-mounted
        // directories point outside the rootfs.
        currentPath = currentPath.appendingPathComponent(item.name)
        updatePathComponents()
        loadItems()
    }

    func goBack() {
        guard canGoBack else { return }
        currentPath = currentPath.deletingLastPathComponent()
        if currentPath.path.count < rootPath.path.count {
            currentPath = rootPath
        }
        pathHistory.removeAll { $0 == currentPath }
        updatePathComponents()
        loadItems()
    }

    func navigateToPathComponent(at index: Int) {
        guard index >= 0 else { return }

        var targetPath = rootPath
        if index > 0 {
            for i in 1...index {
                if i < pathComponents.count {
                    targetPath = targetPath.appendingPathComponent(pathComponents[i])
                }
            }
        }
        currentPath = targetPath
        updatePathComponents()
        loadItems()
    }

    private func updatePathComponents() {
        let rootStd = rootPath.path
        let currentStd = currentPath.path
        let relativePath: String
        if currentStd.hasPrefix(rootStd) {
            relativePath = String(currentStd.dropFirst(rootStd.count))
        } else {
            relativePath = ""
        }
        var components = [rootLabel]
        if !relativePath.isEmpty {
            components += relativePath.split(separator: "/").map(String.init)
        }
        pathComponents = components
    }
}

// MARK: - File Item Model

struct FileItem: Identifiable {
    let id = UUID()
    let url: URL
    let name: String
    let isDirectory: Bool
    let isSymlink: Bool
    let size: Int64
    let modificationDate: Date?
    /// Lowercased extension of the symlink *target* (or of `url` itself when
    /// not a link). Precomputed in `init?` so `iconName` — evaluated in `body`
    /// for every visible row — never has to resolve the link again.
    let resolvedPathExtension: String

    init?(url: URL) {
        self.url = url
        self.name = url.lastPathComponent

        // Single combined resourceValues call covers both symlink detection and
        // file metadata in one syscall per entry. For directories with 10k+
        // items, halving the per-entry work noticeably speeds up listing.
        let allKeys: Set<URLResourceKey> = [
            .isSymbolicLinkKey,
            .isDirectoryKey,
            .fileSizeKey,
            .contentModificationDateKey,
        ]
        let values = try? url.resourceValues(forKeys: allKeys)
        let isLink = values?.isSymbolicLink ?? false
        self.isSymlink = isLink

        if isLink {
            // For symlinks, `.isDirectoryKey`/`.fileSizeKey` from the link URL
            // refer to the link itself. Follow the link to get real target info.
            let resolved = url.resolvingSymlinksInPath()
            let targetValues = try? resolved.resourceValues(forKeys: [
                .isDirectoryKey, .fileSizeKey, .contentModificationDateKey,
            ])
            self.isDirectory = targetValues?.isDirectory ?? false
            self.size = Int64(targetValues?.fileSize ?? 0)
            self.modificationDate = targetValues?.contentModificationDate
            // Capture the target's extension now, while we're already off the
            // main thread and have the resolved URL in hand. `iconName` is read
            // from `body` for every visible row; re-resolving the symlink there
            // meant a `getattrlist(2)` per row per body pass, which blocks the
            // main thread when the link points into a slow or unreachable
            // mounted volume.
            self.resolvedPathExtension = resolved.pathExtension.lowercased()
        } else {
            guard let values else { return nil }
            self.isDirectory = values.isDirectory ?? false
            self.size = Int64(values.fileSize ?? 0)
            self.modificationDate = values.contentModificationDate
            self.resolvedPathExtension = url.pathExtension.lowercased()
        }
    }

    var iconName: String {
        if isDirectory {
            return "folder.fill"
        }

        let ext = resolvedPathExtension
        switch ext {
        case "txt", "md", "json", "xml", "yaml", "yml":
            return "doc.text"
        case "sh", "bash", "zsh":
            return "terminal"
        case "py":
            return "chevron.left.forwardslash.chevron.right"
        case "js", "ts", "swift", "c", "cpp", "h", "m":
            return "curlybraces"
        case "png", "jpg", "jpeg", "gif", "bmp", "svg":
            return "photo"
        case "mp3", "wav", "aac", "flac":
            return "music.note"
        case "mp4", "mov", "avi", "mkv":
            return "film"
        case "zip", "tar", "gz", "bz2", "xz":
            return "doc.zipper"
        case "pdf":
            return "doc.richtext"
        default:
            return "doc"
        }
    }

    var formattedSize: String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: size)
    }

    var formattedDate: String {
        guard let date = modificationDate else { return "" }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return Self.timeFormatter.string(from: date)
        } else if calendar.isDateInYesterday(date) {
            return "Yesterday"
        } else if let daysAgo = calendar.dateComponents([.day], from: date, to: Date()).day, daysAgo < 7 {
            return Self.weekdayFormatter.string(from: date)
        } else {
            return Self.shortDateFormatter.string(from: date)
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()

    private static let weekdayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEEE"
        return f
    }()

    private static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .none
        return f
    }()
}

// MARK: - File Import Picker

private struct FileImportPicker: UIViewControllerRepresentable {
    var onPick: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .item], asCopy: false)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }
    }
}

// MARK: - Directory Picker

private struct DirectoryPickerView: View {
    let rootPath: URL
    let rootLabel: String
    let excludedURL: URL
    let title: String
    let onSelect: (URL) -> Void

    @Environment(\.presentationMode) private var presentationMode
    @State private var currentDir: URL
    @State private var items: [FileItem] = []
    @State private var pathComponents: [String] = []
    /// Monotonic id for the in-flight `loadDirectories` task, so a slow
    /// enumeration that finishes after the user has already navigated
    /// elsewhere doesn't overwrite the newer listing.
    @State private var loadToken: UInt64 = 0

    init(rootPath: URL, rootLabel: String, initialPath: URL? = nil, excludedURL: URL, title: String, onSelect: @escaping (URL) -> Void) {
        self.rootPath = rootPath
        self.rootLabel = rootLabel
        self.excludedURL = excludedURL
        self.title = title
        self.onSelect = onSelect
        let start: URL
        if let initialPath, initialPath.path.hasPrefix(rootPath.path) {
            start = initialPath
        } else {
            start = rootPath
        }
        _currentDir = State(initialValue: start)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Breadcrumb
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(pathComponents.indices, id: \.self) { index in
                        Button { navigateTo(index: index) } label: {
                            Text(pathComponents[index])
                                .font(.caption)
                                .foregroundColor(.blue)
                        }
                        if index < pathComponents.count - 1 {
                            Image(systemName: CompatSymbol.resolve("chevron.right"))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
            .background(Color(UIColor.secondarySystemBackground))

            // Directory list
            if items.isEmpty {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: CompatSymbol.resolve("folder"))
                        .font(.system(size: 48))
                        .foregroundColor(.secondary)
                    Text(AppLocalized("Empty folder"))
                        .foregroundColor(.secondary)
                }
                Spacer()
            } else {
                List {
                    ForEach(items) { item in
                        HStack(spacing: 12) {
                            Image(systemName: CompatSymbol.resolve("folder.fill"))
                                .font(.title2)
                                .foregroundColor(.blue)
                            Text(item.name)
                                .font(.body)
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: CompatSymbol.resolve("chevron.right"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            currentDir = currentDir.appendingPathComponent(item.name)
                            loadDirectories()
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(AppLocalized("Cancel")) { presentationMode.wrappedValue.dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(AppLocalized("Select")) {
                    onSelect(currentDir)
                }
            }
        }
        .onAppear { loadDirectories() }
    }

    /// Enumerate `currentDir`'s subdirectories on a background queue.
    ///
    /// Every call here is a filesystem touch — `resolvingSymlinksInPath()`,
    /// `contentsOfDirectory`, and `FileItem.init?`'s per-child
    /// `resourceValues(forKeys:)` — and `currentDir` can be inside a mounted
    /// external folder backed by a network share or another app's
    /// FileProvider. On such a volume each of those is a synchronous XPC
    /// round-trip to the provider, so running this loop inline from
    /// `.onAppear` (as it used to) blocked the main thread for as long as the
    /// volume took to answer, tripping the 10s scene-update watchdog. Hop off
    /// the main actor and publish results back when done.
    private func loadDirectories() {
        updatePathComponents()
        let dir = currentDir
        let excluded = excludedURL
        loadToken &+= 1
        let token = loadToken
        Task.detached(priority: .userInitiated) {
            let resolved = dir.resolvingSymlinksInPath()
            let fm = FileManager.default
            let contents = (try? fm.contentsOfDirectory(
                at: resolved,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            // Resolve the exclusion once, not once per child.
            let excludedPath = excluded.resolvingSymlinksInPath().path
            let loaded = contents.compactMap { url -> FileItem? in
                let item = FileItem(url: url)
                guard let item, item.isDirectory else { return nil }
                // Exclude the source item's directory to prevent moving into itself
                if url.resolvingSymlinksInPath().path == excludedPath { return nil }
                return item
            }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            await MainActor.run {
                // Drop results from a superseded load (user navigated again
                // while a slow volume was still enumerating).
                guard token == loadToken else { return }
                items = loaded
            }
        }
    }

    private func navigateTo(index: Int) {
        var target = rootPath
        if index > 0 {
            for i in 1...index where i < pathComponents.count {
                target = target.appendingPathComponent(pathComponents[i])
            }
        }
        currentDir = target
        loadDirectories()
    }

    private func updatePathComponents() {
        let rootStd = rootPath.path
        let currentStd = currentDir.path
        var components = [rootLabel]
        if currentStd.hasPrefix(rootStd) {
            let rel = String(currentStd.dropFirst(rootStd.count))
            if !rel.isEmpty {
                components += rel.split(separator: "/").map(String.init)
            }
        }
        pathComponents = components
    }
}

// MARK: - Device root entry [T-device-file-browser]

extension FileBrowserView {
    /// File browser over the real device filesystem ("/"), opening in
    /// /var/mobile. Only meaningful on unsandboxed installs (TrollStore /
    /// jailbreak, `DeviceEnvironmentInfo.current.supportsDeviceShell`);
    /// elsewhere every folder shows "Permission denied". Present it inside a
    /// navigation container like the other FileBrowserView call sites.
    static func deviceRoot(showsCloseButton: Bool = true) -> FileBrowserView {
        FileBrowserView(
            rootPath: URL(fileURLWithPath: "/"),
            initialPath: URL(fileURLWithPath: "/var/mobile"),
            rootLabel: AppLocalized("Device"),
            showsCloseButton: showsCloseButton
        )
    }
}

#Preview {
    CompatNavigationStack {
        FileBrowserView()
    }
}
