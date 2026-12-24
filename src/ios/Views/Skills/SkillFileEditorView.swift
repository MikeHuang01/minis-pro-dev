import Foundation
import SwiftUI
import UIKit

/// R19.2: the skill-file screen is owned end-to-end by UIKit and is presented
/// as an independent `UINavigationController` in a full-screen modal — not as a
/// SwiftUI navigation/list destination holding an in-line text editor.
///
/// Why this shape (R18.2/R18.3/R19 device evidence):
///  - R18.2 kept a `UIViewRepresentable` around a `UITextView` while the SwiftUI
///    destination still carried `@State`/`@Binding` text, an observed store, a
///    conditional toolbar and an overlay. The R18.3 device diagnostic still
///    showed an AttributeGraph loop and ~20 MB/s footprint growth on SKILL.md.
///  - R19 moved the editor into a UIKit `UIViewController` but the screen was
///    still bridged into a SwiftUI navigation list destination. The
///    2026-12-24 device log reached
///    `skills.file.load.end(chars=3896)` then grew 87→2340 MB before
///    `didAppear`. Measuring a representable's text view inside a SwiftUI list
///    row is a layout/measurement surface we no longer want.
///
/// The new flow never gives the whole file to a text/render view on first
/// layout:
///  1. Tap a file row → `SkillFileEditorPresenter.present(...)` grabs the
///     top-most UIKit view controller and presents a fresh
///     `UINavigationController` full-screen. SwiftUI is not in the editor's
///     layout path at all.
///  2. `SkillFilePreviewViewController` reads the (small) skill file once on the
///     main actor, splits it into BOUNDED pages (by line, capped by characters)
///     and shows ONE page in a read-only `UILabel` inside a `UIScrollView`. The
///     first layout pass carries an empty label; the first page is rendered only
///     in `viewDidAppear`, so no file text is measured during the transition
///     that killed R19. No editable TextKit view exists yet.
///  3. Tapping Edit creates the controlled `SkillFileEditorViewController`
///     (an editable `UITextView`) only for files under a hard size cap; huge
///     files stay read-only with an explanation.
///
/// Everything the R18.2/R18.3 work required to keep is preserved: viewing
/// SKILL.md and any regular file, editing, dirty detection, Save (bottom-right),
/// write-back through `SkillStore.writeSkillFile`, error alerting, back
/// navigation, and "no Save means no disk write". Diagnostics are hashed/count
/// only (never file content): `skills.file.load.start/end/didAppear/page/
/// layout/memory/edit.open/edit.first/discard/saved/save.failed/disappear`.
enum SkillFileEditorPresenter {
    /// Present the skill-file screen full-screen from the current top-most
    /// UIKit controller. `onSaved` runs on the main thread after a successful
    /// write so the caller can refresh its snapshotted file list.
    static func present(skillId: String,
                        relativePath: String,
                        onSaved: @escaping () -> Void) {
        guard let top = topMostViewController() else {
            CrashBreadcrumbs.record("skills.file.present.failed",
                                    detail: "no-top-vc skill=\(hash(skillId)) path=\(hash(relativePath))")
            return
        }
        let preview = SkillFilePreviewViewController(skillId: skillId,
                                                     relativePath: relativePath,
                                                     onSaved: onSaved)
        let nav = UINavigationController(rootViewController: preview)
        nav.modalPresentationStyle = .fullScreen
        top.present(nav, animated: true)
    }

    private static func topMostViewController() -> UIViewController? {
        guard var current = Compat14AppWindow.key?.rootViewController else { return nil }
        var hops = 0
        while let presented = current.presentedViewController, hops < 12 {
            current = presented
            hops += 1
        }
        // An alert/action sheet cannot present; anchor on whatever presents it.
        if current is UIAlertController {
            current = current.presentingViewController ?? current
        }
        if let nav = current as? UINavigationController,
           let top = nav.visibleViewController, top !== current {
            return topMostViewController(from: top)
        }
        if let tab = current as? UITabBarController,
           let selected = tab.selectedViewController, selected !== current {
            return topMostViewController(from: selected)
        }
        return current
    }

    private static func topMostViewController(from base: UIViewController) -> UIViewController? {
        var current = base
        while let presented = current.presentedViewController {
            current = presented
        }
        if let nav = current as? UINavigationController,
           let top = nav.visibleViewController, top !== current {
            return topMostViewController(from: top)
        }
        return current
    }

    private static func hash(_ value: String) -> String { CrashBreadcrumbs.hash8(value) }
}

// MARK: - Page model

/// Bounded page slicing for the read-only preview. Pages break on line
/// boundaries when possible and are capped by a character budget so a single
/// pathological line cannot make one page unbounded.
struct SkillFilePage {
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
            if ch == "\n" && bufferCount >= pageCharBudget / 2 {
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
struct SkillFileStats {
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
            if ch == "\n" {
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

// MARK: - Read-only paginated preview

final class SkillFilePreviewViewController: UIViewController {
    private let skillId: String
    private let relativePath: String
    private let onSaved: () -> Void

    private let scrollView = UIScrollView()
    private let contentLabel = UILabel()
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

    init(skillId: String, relativePath: String, onSaved: @escaping () -> Void) {
        self.skillId = skillId
        self.relativePath = relativePath
        self.onSaved = onSaved
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func hash(_ value: String) -> String { CrashBreadcrumbs.hash8(value) }

    private func memoryMB() -> UInt64 { ResourceSampler.vmInfo().footprint >> 20 }

    override func loadView() {
        let root = UIView()
        root.backgroundColor = .systemBackground

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.alwaysBounceVertical = true
        root.addSubview(scrollView)

        contentLabel.translatesAutoresizingMaskIntoConstraints = false
        contentLabel.numberOfLines = 0
        contentLabel.lineBreakMode = .byWordWrapping
        contentLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        contentLabel.textColor = .label
        scrollView.addSubview(contentLabel)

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
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: guide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: prevButton.topAnchor, constant: -8),

            contentLabel.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 12),
            contentLabel.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -12),
            contentLabel.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 16),
            contentLabel.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -16),
            contentLabel.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -32),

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

        navigationItem.title = (relativePath as NSString).lastPathComponent
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: AppLocalized("Done"),
            style: .done,
            target: self,
            action: #selector(doneTapped))
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: AppLocalized("Edit"),
            style: .plain,
            target: self,
            action: #selector(editTapped))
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
            // Render the FIRST page only after the appearance marker: the
            // first layout pass carries an empty label, so it cannot measure
            // file text. R19's crash happened between load.end and didAppear,
            // so this ordering also localises any future failure precisely.
            renderPage()
            recordLayout()
            recordMemory()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Pushing the editor also makes the preview disappear; only the exit
        // from the whole file screen is the `disappear` phase we care about.
        guard isMovingFromParent || navigationController?.isBeingDismissed == true else { return }
        CrashBreadcrumbs.record("skills.file.disappear",
                                detail: "skill=\(hash(skillId)) path=\(hash(relativePath))")
    }

    // MARK: Content

    private func loadContentIfNeeded() {
        guard !didLoadContent else { return }
        didLoadContent = true
        CrashBreadcrumbs.record("skills.file.load.start",
                                detail: "skill=\(hash(skillId)) path=\(hash(relativePath))")
        let loaded = SkillStore.shared.readSkillFile(skillId, relativePath: relativePath) ?? ""
        fullText = loaded
        stats = loaded.skillFileStats()
        pages = SkillFilePaginator.paginate(loaded)
        isEditableSize = stats.utf16Count <= SkillFilePaginator.maxEditableChars
        CrashBreadcrumbs.record("skills.file.load.end",
                                detail: "skill=\(hash(skillId)) path=\(hash(relativePath)) chars=\(stats.utf16Count) lines=\(stats.lineCount) maxLine=\(stats.maxLineLength) pages=\(pages.count) editable=\(isEditableSize) fp=\(memoryMB())MB")
    }

    private func renderPage() {
        guard !pages.isEmpty else { return }
        let page = pages[min(pageIndex, pages.count - 1)]
        contentLabel.text = page.text.isEmpty ? AppLocalized("(empty)") : page.text
        pageLabel.text = String(format: AppLocalized("%lld / %lld"),
                                Int64(pageIndex + 1), Int64(pages.count))
        prevButton.isEnabled = pageIndex > 0
        nextButton.isEnabled = pageIndex < pages.count - 1
        scrollView.setContentOffset(.zero, animated: false)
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

    @objc private func doneTapped() {
        dismiss(animated: true)
    }

    @objc private func editTapped() {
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
            self.onSaved()
        })
        navigationController?.pushViewController(editor, animated: true)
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
        let bounds = contentLabel.bounds
        let content = scrollView.contentSize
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
                self.navigationController?.popViewController(animated: true)
            })
            alert.addAction(UIAlertAction(title: AppLocalized("Cancel"), style: .cancel))
            present(alert, animated: true)
            return
        }
        navigationController?.popViewController(animated: true)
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
            navigationController?.popViewController(animated: true)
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
