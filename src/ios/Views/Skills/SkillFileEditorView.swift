import Foundation
import SwiftUI
import UIKit

/// The typed Settings route carries only the file identity. Its read-only
/// UIKit viewport has no text binding and never proposes a document height.
/// Only Edit presents an independent UIKit navigation controller.
///
/// Why this shape (R18.2/R18.3/R19 device evidence):
///  - R18.2 kept a `UIViewRepresentable` around a `UITextView` while the SwiftUI
///    destination still owned and bound the text, observed a store, and had a
///    conditional toolbar and an overlay. The R18.3 device diagnostic still
///    showed an AttributeGraph loop and ~20 MB/s footprint growth on SKILL.md.
///  - R19 moved the editor into a UIKit `UIViewController` but the screen was
///    still bridged into a SwiftUI navigation list destination. The
///    2026-12-24 device log reached
///    `skills.file.load.end(chars=3896)` then grew 87→2340 MB before
///    `didAppear`. Measuring a representable's text view inside a SwiftUI list
///    row is a layout/measurement surface we no longer want.
///
struct SkillFileScreen: View {
    let skillId: String
    let relativePath: String
    @State private var handle = SkillPreviewHandle()

    var body: some View {
        SkillPreviewViewport(skillId: skillId, relativePath: relativePath, handle: handle)
            .navigationTitle((relativePath as NSString).lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarTrailing) {
                    Button(AppLocalized("Edit")) { handle.preview?.editTapped() }
                }
            }
    }
}

private final class SkillPreviewHandle {
    weak var preview: SkillFilePreviewViewController?
}

private struct SkillPreviewViewport: UIViewControllerRepresentable {
    let skillId: String
    let relativePath: String
    let handle: SkillPreviewHandle

    func makeUIViewController(context: Context) -> SkillFilePreviewViewController {
        let preview = SkillFilePreviewViewController(skillId: skillId, relativePath: relativePath)
        handle.preview = preview
        return preview
    }

    func updateUIViewController(_ controller: SkillFilePreviewViewController, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: SkillFilePreviewViewController,
                      context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height,
              width.isFinite, height.isFinite else { return nil }
        return CGSize(width: width, height: height)
    }
}

// MARK: - Page model

/// Bounded page slicing for the read-only preview. Pages break on line
/// boundaries when possible and are capped by a character budget so a single
/// pathological line cannot make one page unbounded.
struct SkillFilePage: Sendable {
    let text: String
    let charCount: Int
}

enum SkillFilePaginator {
    /// Upper bound on characters shown in one read-only page. Deliberately well
    /// below the ~3896-char file that triggered the R19 crash so a single page
    /// stays trivially cheap to render with a plain `UILabel`.
    static let pageCharBudget = 2000
    /// Absolute cap for opening the editable text view. Larger files stay
    /// read-only; normal SKILL.md / script files are far below this.
    static let maxEditableChars = 100_000

    /// Split `text` into bounded pages. Empty input yields a single empty page
    /// so the UI can still show "no content" without a special case.
    static func paginate(_ text: String) -> [SkillFilePage] {
        guard !text.isEmpty else { return [SkillFilePage(text: "", charCount: 0)] }
        var pages: [SkillFilePage] = []
        var buffer = ""
        var bufferCount = 0
        func flush() {
            guard !buffer.isEmpty else { return }
            pages.append(SkillFilePage(text: buffer, charCount: bufferCount))
            buffer = ""
            bufferCount = 0
        }
        // One pass, no per-character String allocation: never build an array of
        // every line and never let a pathological single line exceed one page.
        // Widths are UTF-16 units (the same unit the diagnostics report) so a
        // page is bounded in exactly the unit UIKit measures. Newlines close a
        // page once it is at least half full; otherwise the hard budget closes.
        func utf16Width(_ ch: Character) -> Int {
            var width = 0
            for scalar in ch.unicodeScalars { width += scalar.value > 0xFFFF ? 2 : 1 }
            return width
        }
        for ch in text {
            let width = utf16Width(ch)
            if bufferCount + width > pageCharBudget, !buffer.isEmpty { flush() }
            buffer.append(ch)
            bufferCount += width
            if ch.isNewline && bufferCount >= pageCharBudget / 2 {
                flush()
            }
        }
        flush()
        if pages.isEmpty { pages.append(SkillFilePage(text: "", charCount: 0)) }
        return pages
    }
}

/// Format-free, privacy-safe summary of a file used by diagnostics. Counts and
/// lengths only — never a slice of the content.
struct SkillFileStats: Sendable {
    let utf16Count: Int
    let lineCount: Int
    let maxLineLength: Int
}

extension String {
    /// Compute the diagnostic stats in one pass without retaining a copy.
    func skillFileStats() -> SkillFileStats {
        var lines = 1
        var maxLen = 0
        var current = 0
        for ch in self {
            if ch.isNewline {
                lines += 1
                if current > maxLen { maxLen = current }
                current = 0
            } else {
                for scalar in ch.unicodeScalars {
                    current += scalar.value > 0xFFFF ? 2 : 1
                }
            }
        }
        if current > maxLen { maxLen = current }
        return SkillFileStats(utf16Count: utf16.count,
                              lineCount: lines,
                              maxLineLength: maxLen)
    }
}

// MARK: - Read-only viewport

/// Every visible chunk has identical typography and margins. Keep its final
/// newline: UILabel doesn't allocate a line fragment after a trailing break,
/// so the next cell continues on the next baseline, including blank lines.
private final class SkillTextCell: UITableViewCell {
    let contentLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        contentLabel.translatesAutoresizingMaskIntoConstraints = false
        contentLabel.numberOfLines = 0
        contentLabel.lineBreakMode = .byWordWrapping
        contentLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        contentLabel.textColor = .label
        contentView.addSubview(contentLabel)
        NSLayoutConstraint.activate([
            contentLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            contentLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            contentLabel.topAnchor.constraint(equalTo: contentView.topAnchor),
            contentLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

final class SkillFilePreviewViewController: UIViewController, UITableViewDataSource {
    private let skillId: String
    private let relativePath: String
    private let table = UITableView(frame: .zero, style: .plain)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var tableBottom: NSLayoutConstraint?
    private var loading: Task<Void, Never>?
    private let pageLabel = UILabel()
    private let prevButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)

    private var pages: [SkillFilePage] = []
    private var pageIndex = 0
    private var fullText: String = ""
    private var stats: SkillFileStats = SkillFileStats(utf16Count: 0, lineCount: 0, maxLineLength: 0)
    private var didLoadContent = false
    private var didRecordAppear = false
    private var isEditableSize = false

    init(skillId: String, relativePath: String) {
        self.skillId = skillId
        self.relativePath = relativePath
        super.init(nibName: nil, bundle: nil)
    }

    deinit { loading?.cancel() }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func hash(_ value: String) -> String { CrashBreadcrumbs.hash8(value) }

    private func memoryMB() -> UInt64 { ResourceSampler.vmInfo().footprint >> 20 }

    override func loadView() {
        let root = UIView()
        root.backgroundColor = .systemBackground

        table.translatesAutoresizingMaskIntoConstraints = false
        table.dataSource = self
        table.separatorStyle = .none
        table.contentInsetAdjustmentBehavior = .never
        table.contentInset = UIEdgeInsets(top: 12, left: 0, bottom: 12, right: 0)
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 600
        table.register(SkillTextCell.self, forCellReuseIdentifier: "chunk")
        root.addSubview(table)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(spinner)
        spinner.startAnimating()

        pageLabel.translatesAutoresizingMaskIntoConstraints = false
        pageLabel.font = .preferredFont(forTextStyle: .caption1)
        pageLabel.textColor = .secondaryLabel
        pageLabel.textAlignment = .center
        root.addSubview(pageLabel)

        prevButton.translatesAutoresizingMaskIntoConstraints = false
        configurePageButton(prevButton, title: AppLocalized("Previous"), action: #selector(prevPage))
        root.addSubview(prevButton)

        nextButton.translatesAutoresizingMaskIntoConstraints = false
        configurePageButton(nextButton, title: AppLocalized("Next"), action: #selector(nextPage))
        root.addSubview(nextButton)

        let guide = root.safeAreaLayoutGuide
        tableBottom = table.bottomAnchor.constraint(equalTo: guide.bottomAnchor)
        tableBottom?.isActive = true
        for control in [prevButton, nextButton, pageLabel] as [UIView] { control.isHidden = true }
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: guide.topAnchor),
            table.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            spinner.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: root.centerYAnchor),

            prevButton.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
            prevButton.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -8),
            nextButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -16),
            nextButton.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -8),
            pageLabel.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
            pageLabel.centerYAnchor.constraint(equalTo: prevButton.centerYAnchor),
            pageLabel.leadingAnchor.constraint(greaterThanOrEqualTo: prevButton.trailingAnchor, constant: 8),
            pageLabel.trailingAnchor.constraint(lessThanOrEqualTo: nextButton.leadingAnchor, constant: -8),
        ])
        view = root
    }

    private func configurePageButton(_ button: UIButton, title: String, action: Selector) {
        var config = UIButton.Configuration.tinted()
        config.title = title
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14)
        button.configuration = config
        button.addTarget(self, action: action, for: .touchUpInside)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        loadContentIfNeeded()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !didRecordAppear {
            didRecordAppear = true
            CrashBreadcrumbs.record("skills.file.didAppear",
                                    detail: "skill=\(hash(skillId)) path=\(hash(relativePath)) pages=\(pages.count) chars=\(stats.utf16Count)")
            recordLayout()
            recordMemory()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard presentedViewController == nil else { return }
        CrashBreadcrumbs.record("skills.file.disappear",
                                detail: "skill=\(hash(skillId)) path=\(hash(relativePath))")
    }

    // MARK: Content

    private func loadContentIfNeeded() {
        guard !didLoadContent else { return }
        didLoadContent = true
        CrashBreadcrumbs.record("skills.file.load.start",
                                detail: "skill=\(hash(skillId)) path=\(hash(relativePath))")
        let dirs = SkillStore.shared.skillSearchDirectories(for: skillId)
        let path = relativePath
        let worker = Task.detached(priority: .userInitiated) { () -> (String, SkillFileStats, [SkillFilePage])? in
            // Same Library-first lookup as SkillStore.readSkillFile. Keep disk I/O
            // and the full UTF-16/statistics walk off the navigation thread.
            for dir in [dirs.library, dirs.rootfs] {
                guard !Task.isCancelled else { return nil }
                guard let loaded = try? String(contentsOf: dir.appendingPathComponent(path), encoding: .utf8) else { continue }
                let stats = loaded.skillFileStats()
                guard !Task.isCancelled else { return nil }
                let pages = SkillFilePaginator.paginate(loaded)
                return (stats.utf16Count <= SkillFilePaginator.maxEditableChars ? loaded : "", stats, pages)
            }
            return nil
        }
        loading = Task { [weak self] in
            let result = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled, let self else { return }
            self.spinner.stopAnimating()
            guard let (loaded, stats, pages) = result else {
                let message = UILabel()
                message.numberOfLines = 0
                message.textAlignment = .center
                message.text = AppLocalized("Unable to read this file as text.")
                self.table.backgroundView = message
                return
            }
            self.fullText = loaded
            self.stats = stats
            self.pages = pages
            self.isEditableSize = stats.utf16Count <= SkillFilePaginator.maxEditableChars
            self.renderPage()
            CrashBreadcrumbs.record("skills.file.load.end",
                                    detail: "skill=\(self.hash(self.skillId)) path=\(self.hash(path)) chars=\(stats.utf16Count) lines=\(stats.lineCount) maxLine=\(stats.maxLineLength) pages=\(pages.count) editable=\(self.isEditableSize) fp=\(self.memoryMB())MB")
        }
    }

    private var paged: Bool { !isEditableSize && pages.count > 1 }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        paged ? 1 : pages.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let cell = tableView.dequeueReusableCell(withIdentifier: "chunk", for: indexPath) as? SkillTextCell else {
            return UITableViewCell()
        }
        let page = pages[paged ? pageIndex : indexPath.row]
        cell.contentLabel.text = page.text.isEmpty ? AppLocalized("(empty)") : page.text
        return cell
    }

    private func renderPage() {
        guard !pages.isEmpty else { return }
        let page = pages[min(pageIndex, pages.count - 1)]
        for control in [prevButton, nextButton, pageLabel] as [UIView] { control.isHidden = !paged }
        tableBottom?.constant = paged ? -56 : 0
        pageLabel.text = String(format: AppLocalized("%lld / %lld"),
                                Int64(pageIndex + 1), Int64(pages.count))
        prevButton.isEnabled = pageIndex > 0
        nextButton.isEnabled = pageIndex < pages.count - 1
        table.reloadData()
        table.setContentOffset(CGPoint(x: 0, y: -table.contentInset.top), animated: false)
        CrashBreadcrumbs.record("skills.file.page",
                                detail: "skill=\(hash(skillId)) i=\(pageIndex + 1)/\(pages.count) pageChars=\(page.charCount)")
    }

    @objc private func prevPage() {
        guard pageIndex > 0 else { return }
        pageIndex -= 1
        renderPage()
    }

    @objc private func nextPage() {
        guard pageIndex < pages.count - 1 else { return }
        pageIndex += 1
        renderPage()
    }

    func editTapped() {
        guard presentedViewController == nil, !pages.isEmpty else { return }
        guard isEditableSize else {
            let alert = UIAlertController(
                title: AppLocalized("Read-only"),
                message: AppLocalized("This file is too large to edit in place. It is shown read-only in pages."),
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: AppLocalized("OK"), style: .default))
            present(alert, animated: true)
            return
        }
        let editor = SkillFileEditorViewController(skillId: skillId,
                                                   relativePath: relativePath,
                                                   initialText: fullText,
                                                   onSaved: { [weak self] savedText in
            guard let self else { return }
            self.applySavedText(savedText)
        })
        let nav = UINavigationController(rootViewController: editor)
        nav.modalPresentationStyle = .fullScreen
        present(nav, animated: true)
    }

    /// After a save, refresh the preview so returning to it shows the new
    /// content and the page bounds recompute.
    private func applySavedText(_ text: String) {
        fullText = text
        stats = text.skillFileStats()
        pages = SkillFilePaginator.paginate(text)
        isEditableSize = stats.utf16Count <= SkillFilePaginator.maxEditableChars
        if pageIndex >= pages.count { pageIndex = max(0, pages.count - 1) }
        renderPage()
    }

    private func recordLayout() {
        let bounds = table.bounds
        let content = table.contentSize
        CrashBreadcrumbs.record("skills.file.layout",
                                detail: "skill=\(hash(skillId)) w=\(Int(bounds.width)) h=\(Int(bounds.height)) cw=\(Int(content.width)) ch=\(Int(content.height)) pages=\(pages.count)")
    }

    private func recordMemory() {
        CrashBreadcrumbs.record("skills.file.memory",
                                detail: "skill=\(hash(skillId)) fp=\(memoryMB())MB")
    }
}

// MARK: - Controlled editor (created only after Edit)

final class SkillFileEditorViewController: UIViewController, UITextViewDelegate {
    private let skillId: String
    private let relativePath: String
    private var onSaved: (String) -> Void

    private let textView = UITextView()
    private let saveButton = UIButton(type: .system)
    private var baselineText: String = ""
    private var applyingProgrammaticText = false
    private var didRecordEdit = false
    private var didRecordAppear = false
    private var isSaving = false
    private var didConfirmBack = false

    init(skillId: String,
         relativePath: String,
         initialText: String,
         onSaved: @escaping (String) -> Void) {
        self.skillId = skillId
        self.relativePath = relativePath
        self.onSaved = onSaved
        super.init(nibName: nil, bundle: nil)
        // Seed the baseline before loadView so the first layout already has the
        // final text; the file is already known small enough (checked by the
        // preview) so assigning it to one editable view is the controlled path.
        baselineText = initialText
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func hash(_ value: String) -> String { CrashBreadcrumbs.hash8(value) }

    private func memoryMB() -> UInt64 { ResourceSampler.vmInfo().footprint >> 20 }

    override func loadView() {
        let root = UIView()
        root.backgroundColor = .systemBackground

        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.delegate = self
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.autocorrectionType = .no
        textView.autocapitalizationType = .none
        textView.smartDashesType = .no
        textView.smartQuotesType = .no
        textView.smartInsertDeleteType = .no
        textView.isEditable = true
        textView.isSelectable = true
        textView.alwaysBounceVertical = true
        textView.backgroundColor = .clear
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 80, right: 8)
        // Suppress delegate-driven dirty handling for the programmatic seed so
        // the initial fill can never be mistaken for a user edit.
        applyingProgrammaticText = true
        textView.text = baselineText
        applyingProgrammaticText = false
        root.addSubview(textView)

        saveButton.translatesAutoresizingMaskIntoConstraints = false
        var config = UIButton.Configuration.filled()
        config.title = AppLocalized("Save")
        config.contentInsets = NSDirectionalEdgeInsets(top: 9, leading: 18, bottom: 9, trailing: 18)
        saveButton.configuration = config
        saveButton.accessibilityLabel = AppLocalized("Save")
        saveButton.addTarget(self, action: #selector(saveTapped), for: .touchUpInside)
        saveButton.isHidden = true
        root.addSubview(saveButton)

        let guide = root.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: guide.topAnchor),
            textView.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
            saveButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -20),
            saveButton.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -20),
        ])
        view = root

        navigationItem.title = (relativePath as NSString).lastPathComponent
        navigationItem.largeTitleDisplayMode = .never
        // Replace the system back button so an unsaved edit can be confirmed
        // before popping back to the preview.
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: AppLocalized("Back"),
            style: .plain,
            target: self,
            action: #selector(backTapped))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        updateDirtyState()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didRecordAppear else { return }
        didRecordAppear = true
        CrashBreadcrumbs.record("skills.file.edit.open",
                                detail: "skill=\(hash(skillId)) path=\(hash(relativePath)) chars=\((textView.text ?? "").utf16.count) fp=\(memoryMB())MB")
    }

    private func updateDirtyState() {
        let dirty = (textView.text ?? "") != baselineText
        saveButton.isHidden = !dirty
        saveButton.isEnabled = dirty && !isSaving
    }

    func textViewDidChange(_ textView: UITextView) {
        guard !applyingProgrammaticText else { return }
        updateDirtyState()
        if !didRecordEdit {
            didRecordEdit = true
            CrashBreadcrumbs.record("skills.file.edit.first",
                                    detail: "chars=\((textView.text ?? "").utf16.count)")
        }
    }

    @objc private func backTapped() {
        if (textView.text ?? "") != baselineText && !didConfirmBack {
            let alert = UIAlertController(
                title: AppLocalized("Unsaved changes"),
                message: nil,
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: AppLocalized("Discard"), style: .destructive) { [weak self] _ in
                guard let self else { return }
                self.didConfirmBack = true
                CrashBreadcrumbs.record("skills.file.discard",
                                        detail: "skill=\(self.hash(self.skillId)) path=\(self.hash(self.relativePath))")
                self.dismiss(animated: true)
            })
            alert.addAction(UIAlertAction(title: AppLocalized("Cancel"), style: .cancel))
            present(alert, animated: true)
            return
        }
        dismiss(animated: true)
    }

    @objc private func saveTapped() {
        guard !isSaving else { return }
        let content = textView.text ?? ""
        isSaving = true
        updateDirtyState()
        defer { isSaving = false; updateDirtyState() }
        do {
            try SkillStore.shared.writeSkillFile(skillId, relativePath: relativePath, content: content)
            baselineText = content
            CrashBreadcrumbs.record("skills.file.saved",
                                    detail: "skill=\(hash(skillId)) path=\(hash(relativePath)) chars=\(content.utf16.count)")
            onSaved(content)
            dismiss(animated: true)
        } catch {
            CrashBreadcrumbs.record("skills.file.save.failed",
                                    detail: "skill=\(hash(skillId)) path=\(hash(relativePath)) error=\(type(of: error))")
            let alert = UIAlertController(title: AppLocalized("Error"),
                                          message: error.localizedDescription,
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: AppLocalized("OK"), style: .default))
            present(alert, animated: true)
        }
    }
}
